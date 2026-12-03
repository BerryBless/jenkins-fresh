stack=$1

out=$(user_home)/jenkins-fresh-workspace.tar
dirs=$(find "$stack" -name watch_last_rev.txt -type f -printf '%h\n' | sed 's:^/::' | sort -u)
if [ -z "$dirs" ]; then
    echo "WORKSPACE=none"
    exit 0
fi
print_cursors "$stack"
parents=$(for d in $dirs; do
    p=$(dirname "$d")
    while [ "/$p" != "$stack" ] && [ "$p" != . ]; do echo "$p"; p=$(dirname "$p"); done
done | sort -u)
tar --numeric-owner -C / -cf "$out" --no-recursion $parents --recursion $dirs
chown "${SUDO_USER:-root}" "$out"
chmod 600 "$out"
echo "WORKSPACE_FILE=$out"
echo "WORKSPACE_SHA256=$(sha256sum "$out" | cut -d' ' -f1)"
