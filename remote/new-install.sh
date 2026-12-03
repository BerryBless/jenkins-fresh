stack=$1
compose_rel=$2
http_port=$3
new_url=$4
want_sha=$5

command -v docker >/dev/null || fail "새 장비에 Docker가 없다. docker 단계를 먼저 실행한다."
command -v python3 >/dev/null || fail "python3 가 없다."
[ ! -e "$stack" ] || fail "$stack 가 이미 있다. 덮어쓰지 않는다."
file=$(user_home)/jenkins-fresh-export.tar
check_sha "$file" "$want_sha"

staging=$(mktemp -d)
tar -C "$staging" -xf "$file"
. "$staging/info.env"
[ -n "${AGENT_SERVICE:-}" ] && [ -d "$staging/build/$AGENT_SERVICE" ] || fail "내보낸 묶음에 에이전트 빌드 폴더가 없다. export-old 를 다시 실행한다."

meta=$stack/.jenkins-fresh
compose=$stack/$compose_rel
setup=
done_ok=0
on_exit() {
    if [ -n "$setup" ]; then rm -f "$setup"; fi
    [ "$done_ok" = 1 ] && return
    echo "설치가 중간에 멈췄다. 다시 하려면 새 장비에서 지운 뒤 install-new 를 다시 실행한다:" >&2
    echo "  sudo docker compose -f $compose down; sudo rm -rf $stack" >&2
}
trap on_exit EXIT
install -d -m 700 "$stack"
mv "$staging" "$meta"
chmod 700 "$meta"

deploy=$(dirname "$compose")
install -d "$deploy"
cp "$meta/compose.json" "$compose"
cp -a "$meta/build" "$deploy/build"
install -d "$deploy/build/$CONTROLLER_SERVICE"
cp "$meta/plugins.txt" "$deploy/build/$CONTROLLER_SERVICE/plugins.txt"
cat > "$deploy/build/$CONTROLLER_SERVICE/Dockerfile" <<'EOF'
ARG JENKINS_IMAGE
FROM ${JENKINS_IMAGE}
COPY plugins.txt /usr/share/jenkins/ref/plugins.txt
RUN jenkins-plugin-cli --plugin-file /usr/share/jenkins/ref/plugins.txt
EOF

while IFS=$'\t' read -r dir owner; do
    install -d -o "${owner%:*}" -g "${owner#*:}" "$dir"
done < "$meta/binds.tsv"
owner=$(stat -c '%u:%g' "$HOME_PATH")
cp -a "$meta/home/." "$HOME_PATH/"

while IFS=$'\t' read -r path root _; do
    case "$root" in
        flow-definition|project|matrix-project|maven2-moduleset) job_xml set "$HOME_PATH/$path" true ;;
    esac
done < "$meta/jobs.tsv"

python3 - "$HOME_PATH" "$new_url" <<'PY'
import os, re, sys
home, url = sys.argv[1:]
loc = os.path.join(home, "jenkins.model.JenkinsLocationConfiguration.xml")
if os.path.exists(loc):
    x = open(loc, encoding="utf-8").read()
    if "<jenkinsUrl>" in x:
        x = re.sub(r"<jenkinsUrl>.*?</jenkinsUrl>", "<jenkinsUrl>%s</jenkinsUrl>" % url, x)
    else:
        x = x.replace("</jenkins.model.JenkinsLocationConfiguration>", "  <jenkinsUrl>%s</jenkinsUrl>\n</jenkins.model.JenkinsLocationConfiguration>" % url)
else:
    x = "<?xml version='1.1' encoding='UTF-8'?>\n<jenkins.model.JenkinsLocationConfiguration>\n  <jenkinsUrl>%s</jenkinsUrl>\n</jenkins.model.JenkinsLocationConfiguration>\n" % url
open(loc, "w", encoding="utf-8").write(x)
PY

install -d "$HOME_PATH/init.groovy.d"
cat > "$HOME_PATH/init.groovy.d/jenkins-fresh-setup.groovy" <<'EOF'
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import jenkins.model.Jenkins
import hudson.security.HudsonPrivateSecurityRealm
import hudson.security.FullControlOnceLoggedInAuthorizationStrategy
import com.cloudbees.plugins.credentials.CredentialsScope
import com.cloudbees.plugins.credentials.SystemCredentialsProvider
import com.cloudbees.plugins.credentials.domains.Domain
import com.cloudbees.plugins.credentials.impl.UsernamePasswordCredentialsImpl

def j = Jenkins.get()
def home = j.rootDir
def input = new File(home, '.jenkins-fresh-setup')
if (input.exists()) {
    def lines = input.readLines('UTF-8')
    input.delete()
    def realm = new HudsonPrivateSecurityRealm(false)
    def store = SystemCredentialsProvider.getInstance().getStore()
    def report = []
    lines.each { line ->
        if (line.startsWith('ADMIN\t')) {
            def f = line.split('\t', 3)
            realm.createAccount(f[1], f[2])
        } else if (line.startsWith('CRED\t')) {
            def f = line.split('\t', 5)
            store.addCredentials(Domain.global(), new UsernamePasswordCredentialsImpl(CredentialsScope.GLOBAL, f[1], f[3], f[2], f[4]))
        } else if (line.startsWith('AGENT\t')) {
            def name = line.substring(6)
            def c = j.getComputer(name)
            def secret = new File(home, '.jenkins-fresh-agent-secret').toPath()
            Files.write(secret, (c == null ? '' : c.jnlpMac).getBytes('UTF-8'))
            Files.setPosixFilePermissions(secret, PosixFilePermissions.fromString('rw-------'))
        }
    }
    j.securityRealm = realm
    def strategy = new FullControlOnceLoggedInAuthorizationStrategy()
    strategy.allowAnonymousRead = false
    j.authorizationStrategy = strategy
    j.save()
    report << "SECURITY=${j.securityRealm.class.simpleName} ${j.authorizationStrategy.class.simpleName}"
    report << "FAILED_PLUGINS=${j.pluginManager.failedPlugins*.name.join(',')}"
    report << "PLUGINS_ACTIVE=${j.pluginManager.plugins.findAll { it.active }.size()}"
    j.getAllItems(hudson.model.Job).each { report << "NEW_JOB=${it.fullName} disabled=${it.respondsTo('isDisabled') ? it.disabled : 'n/a'}" }
    j.nodes.each { report << "NEW_NODE=${it.nodeName}" }
    store.getCredentials(Domain.global()).each { report << "NEW_CREDENTIAL=${it.id}" }
    report << "NUM_EXECUTORS=${j.numExecutors}"
    new File(home, '.jenkins-fresh-report').text = report.join('\n') + '\n'
}
new File(home, 'init.groovy.d/jenkins-fresh-setup.groovy').delete()
EOF
chown -R "$owner" "$HOME_PATH"

env_file=$deploy/.env
printf 'BIND_ADDRESS=127.0.0.1\nHTTP_PORT=%s\nAGENT_SECRET=\n' "$http_port" > "$env_file"
chmod 600 "$env_file"
flags=$(profile_flags "$compose")
docker compose -f "$compose" $flags build
echo "IMAGES=built"

setup=$HOME_PATH/.jenkins-fresh-setup
ask_secret() {
    local label=$1 a b
    while true; do
        read -r -s -p "$label: " a < /dev/tty; echo > /dev/tty
        read -r -s -p "$label 다시: " b < /dev/tty; echo > /dev/tty
        if [ -z "$a" ]; then echo "  비어 있다." > /dev/tty
        elif [ "$a" != "$b" ]; then echo "  두 번 입력이 다르다." > /dev/tty
        else printf '%s' "$a"; return; fi
    done
}
read -r -p "새 Jenkins 관리자 계정 [admin]: " admin_user < /dev/tty
admin_user=${admin_user:-admin}
admin_pass=$(ask_secret "새 Jenkins 관리자($admin_user) 암호")
install -m 600 -o "${owner%:*}" -g "${owner#*:}" /dev/null "$setup"
printf 'ADMIN\t%s\t%s\n' "$admin_user" "$admin_pass" >> "$setup"
while IFS=$'\t' read -r cid cuser cdesc; do
    pass=$(ask_secret "자격 증명 $cid (계정 $cuser) 암호")
    printf 'CRED\t%s\t%s\t%s\t%s\n' "$cid" "$cuser" "$cdesc" "$pass" >> "$setup"
done < <(cat "$meta/credentials.tsv")
printf 'AGENT\t%s\n' "$AGENT_NODE" >> "$setup"
unset admin_pass pass

report=$HOME_PATH/.jenkins-fresh-report
docker compose -f "$compose" up -d "$CONTROLLER_SERVICE"
for _ in $(seq 1 300); do
    [ -f "$report" ] && break
    sleep 2
done
if [ ! -f "$report" ]; then
    docker compose -f "$compose" logs --tail 40 "$CONTROLLER_SERVICE" >&2 || true
    fail "Jenkins 초기 설정이 600초 안에 끝나지 않았다."
fi
cat "$report"
grep -q '^FAILED_PLUGINS=$' "$report" || fail "불러오지 못한 플러그인이 있다(위 FAILED_PLUGINS)."
secret_file=$HOME_PATH/.jenkins-fresh-agent-secret
[ -s "$secret_file" ] || fail "노드 $AGENT_NODE 의 secret 을 만들지 못했다. 기존 nodes/$AGENT_NODE 설정을 확인한다."
printf 'BIND_ADDRESS=0.0.0.0\nHTTP_PORT=%s\nAGENT_SECRET=%s\n' "$http_port" "$(cat "$secret_file")" > "$env_file"
rm -f "$secret_file"

since=$(date +%s)
docker compose -f "$compose" $flags up -d
jenkins_status "$PROJECT"
wait_agent_connected "$(docker compose -f "$compose" $flags ps -q "$AGENT_SERVICE")" "$since"
echo "NEW_URL=$new_url"
done_ok=1
echo "STATUS=installed_jobs_disabled"
