stack=$1
compose=$stack/$2
want_sha=$3

meta=$stack/.jenkins-fresh
[ -f "$meta/info.env" ] || fail "$meta 가 없다. install-new 를 먼저 실행한다."
. "$meta/info.env"
flags=$(profile_flags "$compose")

if [ "$want_sha" != none ]; then
    file=$(user_home)/jenkins-fresh-workspace.tar
    check_sha "$file" "$want_sha"
fi
docker compose -f "$compose" $flags stop
if [ "$want_sha" != none ]; then
    tar --numeric-owner -C / -xf "$file"
fi

while IFS=$'\t' read -r path root disabled; do
    case "$root" in
        flow-definition|project|matrix-project|maven2-moduleset) ;;
        *) continue ;;
    esac
    [ "$disabled" = false ] && job_xml set "$HOME_PATH/$path" false
    echo "JOB=$path $(job_xml get "$HOME_PATH/$path")"
done < "$meta/jobs.tsv"

since=$(date +%s)
docker compose -f "$compose" $flags up -d
jenkins_status "$PROJECT"
wait_agent_connected "$(docker compose -f "$compose" $flags ps -q "$AGENT_SERVICE")" "$since"
print_cursors "$stack"
echo "STATUS=cut_over"
