start_all()
env = {"KUBECONFIG": k3s_server_1.kubeconfig()}

with subtest("the app starts"):
    host.succeed("kubectl apply -f deploy/", env=env)
    host.wait_until_succeeds("kubectl rollout status deployment/web --timeout=5s", env=env)

with subtest("it answers on every node"):
    for node in nodes.values():
        node.wait_until_succeeds("curl -sf http://localhost:30080/hostname", timeout=60)

with subtest("it survives the restart of a node"):
    k3s_agent_1.stop()
    k3s_agent_1.start()
    k3s_agent_1.wait_until_succeeds("curl -sf http://localhost:30080/hostname", timeout=120)
