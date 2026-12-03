stack=$1
compose=$stack/$2

command -v python3 >/dev/null || fail "python3 가 없다."
project=$(compose_project "$compose")
containers=$(project_containers "$project")
[ -n "$containers" ] || fail "프로젝트 $project 의 컨테이너가 없다."
check_bind_layout "$stack" "$project" || fail "데이터가 $stack 아래 바인드 마운트만이 아니다. 이 도구로 옮기지 않는다."

home=
for c in $containers; do
    h=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/jenkins_home"}}{{.Source}}{{end}}{{end}}' "$c")
    [ -n "$h" ] && home=$h
done
[ -n "$home" ] && [ -f "$home/config.xml" ] || fail "Jenkins 홈(/var/jenkins_home 마운트)을 찾지 못했다."

work=/var/backups/jenkins-fresh/export-$(date +%Y%m%d-%H%M%S)
install -d -m 700 "$work" "$work/home" "$work/build"
resolved=$(mktemp)
trap 'rm -f "$resolved"' EXIT
docker compose -f "$compose" $(profile_flags "$compose") config --format json > "$resolved"

python3 - "$resolved" "$work" "$stack" <<'PY'
import json, os, shlex, sys
src, work, stack = sys.argv[1:]
cfg = json.load(open(src))
svcs = cfg["services"]
ctrl = [n for n, s in svcs.items() if any(v.get("target") == "/var/jenkins_home" for v in s.get("volumes") or [])]
if len(ctrl) != 1:
    sys.exit("ERROR: /var/jenkins_home 을 마운트한 서비스가 %d개다." % len(ctrl))
ctrl = ctrl[0]
if svcs[ctrl].get("build"):
    sys.exit("ERROR: 컨트롤러 이미지를 직접 빌드하는 구성은 지원하지 않는다.")
info = {"PROJECT": cfg["name"], "CONTROLLER_SERVICE": ctrl, "CONTROLLER_IMAGE": svcs[ctrl]["image"]}
contexts, binds = [], set()
for name, s in svcs.items():
    env = s.get("environment") or {}
    for key in list(env):
        if any(w in key.upper() for w in ("SECRET", "PASSWORD", "TOKEN")):
            var = "AGENT_SECRET" if name != ctrl and "SECRET" in key.upper() else key
            env[key] = "${%s}" % var
            print("SECRET_ENV=%s %s -> .env %s" % (name, key, var))
            if var == "AGENT_SECRET":
                info["AGENT_SERVICE"] = name
                info["AGENT_NODE"] = next((v for k, v in env.items() if k.upper().endswith("AGENT_NAME")), name)
    for p in s.get("ports") or []:
        if p.get("target") == 8080:
            p["host_ip"] = "${BIND_ADDRESS}"
            p["published"] = "${HTTP_PORT}"
    if s.get("build"):
        contexts.append((name, s["build"]["context"]))
        s["build"]["context"] = "./build/" + name
    for v in s.get("volumes") or []:
        if v.get("type") == "bind":
            binds.add(v["source"])
            if v.get("target") == "/var/jenkins_home":
                info["HOME_PATH"] = v["source"]
agent = info.get("AGENT_SERVICE")
if not agent:
    sys.exit("ERROR: 에이전트 서비스(SECRET 환경 변수가 있는 서비스)를 찾지 못했다.")
if not any(name == agent for name, _ in contexts):
    sys.exit("ERROR: 에이전트 서비스 %s 에 build 항목이 없다. 이 도구는 기존 빌드 폴더(Dockerfile)로 새 장비에서 다시 빌드한다. Compose에 build.context 를 적거나, 빌드 폴더 위치를 확인한 뒤 다시 실행한다." % agent)
c = svcs[ctrl]
c["build"] = {"context": "./build/" + ctrl, "args": {"JENKINS_IMAGE": c["image"]}}
c["image"] = "jenkins-fresh/controller:local"
env = c.setdefault("environment", {})
opts = env.get("JAVA_OPTS") or ""
if "runSetupWizard" not in opts:
    env["JAVA_OPTS"] = (opts + " -Djenkins.install.runSetupWizard=false").strip()
json.dump(cfg, open(os.path.join(work, "compose.json"), "w"), indent=2)
with open(os.path.join(work, "contexts.tsv"), "w") as f:
    for name, ctx in contexts:
        f.write("%s\t%s\n" % (name, ctx))
with open(os.path.join(work, "binds.txt"), "w") as f:
    for b in sorted(binds):
        f.write(b + "\n")
with open(os.path.join(work, "info.env"), "w") as f:
    for k, v in info.items():
        f.write("%s=%s\n" % (k, shlex.quote(v)))
        print("%s=%s" % (k, v))
PY
rm -f "$resolved"

while IFS=$'\t' read -r name ctx; do
    [ -d "$ctx" ] || fail "$name 의 빌드 폴더가 없다: $ctx"
    install -d "$work/build/$name"
    tar -C "$ctx" --exclude=.env --exclude=.git -cf - . | tar -C "$work/build/$name" -xf -
    echo "BUILD_CONTEXT=$name $ctx"
done < "$work/contexts.tsv"

: > "$work/binds.tsv"
while read -r b; do
    [ -d "$b" ] || fail "디렉터리가 아닌 바인드 마운트는 지원하지 않는다: $b"
    printf '%s\t%s\n' "$b" "$(stat -c '%u:%g' "$b")" >> "$work/binds.tsv"
done < "$work/binds.txt"
rm -f "$work/binds.txt"

cd "$home"
cp config.xml "$work/home/"
for f in *.xml; do
    case "$f" in config.xml|credentials.xml|queue.xml) continue ;; esac
    if grep -q '{AQAAAB' "$f"; then
        echo "SKIPPED_SECRET=$f"
    else
        cp "$f" "$work/home/"
    fi
done

: > "$work/jobs.tsv"
while read -r f; do
    read -r root disabled < <(job_xml get "$f")
    install -d "$work/home/$(dirname "$f")"
    cp "$f" "$work/home/$f"
    printf '%s\t%s\t%s\n' "$f" "$root" "$disabled" >> "$work/jobs.tsv"
    echo "JOB=$(dirname "$f" | sed 's:^jobs/::; s:/jobs/:/:g') $root disabled=$disabled"
done < <(find jobs -name config.xml -not -path '*/builds/*' -not -path '*/branches/*' | sort)

for f in nodes/*/config.xml; do
    [ -f "$f" ] || continue
    install -d "$work/home/$(dirname "$f")"
    cp "$f" "$work/home/$f"
    echo "NODE=$(basename "$(dirname "$f")")"
done

bad=$(grep -rl '{AQAAAB' "$work/home" || true)
[ -z "$bad" ] || fail "암호화된 값이 든 설정이 있다. 새 장비에서는 풀 수 없으므로 멈춘다: $bad"

: > "$work/plugins.txt"
for d in plugins/*/; do
    name=$(basename "$d")
    if [ -e "plugins/$name.jpi.disabled" ] || [ -e "plugins/$name.hpi.disabled" ]; then
        echo "DISABLED_PLUGIN=$name"
        continue
    fi
    m=$d/META-INF/MANIFEST.MF
    [ -f "$m" ] || continue
    short=$(tr -d '\r' < "$m" | sed -n 's/^Short-Name: //p')
    version=$(tr -d '\r' < "$m" | sed -n 's/^Plugin-Version: //p')
    echo "$short:$version" >> "$work/plugins.txt"
done
echo "PLUGINS=$(wc -l < "$work/plugins.txt")"

if [ -f credentials.xml ]; then
    python3 - credentials.xml "$work/credentials.tsv" <<'PY'
import html, re, sys
x = open(sys.argv[1], encoding="utf-8").read()
tag = "com.cloudbees.plugins.credentials.impl.UsernamePasswordCredentialsImpl"
up = {}
for m in re.finditer(r"<%s(?:\s[^>]*)?>(.*?)</%s>" % (re.escape(tag), re.escape(tag)), x, re.S):
    get = lambda k: html.unescape((re.search(r"<%s>(.*?)</%s>" % (k, k), m.group(1), re.S) or [None, ""])[1])
    up[get("id")] = (get("username"), get("description"))
with open(sys.argv[2], "w", encoding="utf-8") as f:
    for cid, (user, desc) in up.items():
        f.write("%s\t%s\t%s\n" % (cid, user, desc.replace("\t", " ").replace("\n", " ")))
        print("CREDENTIAL=%s %s" % (cid, user))
for cid in re.findall(r"<id>(.*?)</id>", x):
    if html.unescape(cid) not in up:
        print("MANUAL_CREDENTIAL=%s" % html.unescape(cid))
PY
else
    : > "$work/credentials.tsv"
fi

out=$(user_home)/jenkins-fresh-export.tar
tar -C "$work" -cf "$out" .
chown "${SUDO_USER:-root}" "$out"
chmod 600 "$out"
echo "EXPORT_DIR=$work"
echo "EXPORT_FILE=$out"
echo "EXPORT_SHA256=$(sha256sum "$out" | cut -d' ' -f1)"
echo "STATUS=exported"
