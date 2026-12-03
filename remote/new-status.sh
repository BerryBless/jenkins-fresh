stack=$1
compose=$stack/$2

project=$(compose_project "$compose")
echo "DOCKER_ENABLED=$(systemctl is-enabled docker)"
jenkins_status "$project"
print_cursors "$stack"
