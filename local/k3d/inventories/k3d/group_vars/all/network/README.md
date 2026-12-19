k3d.sh mounts its work directory's `vars/` here, which holds the network's
crypto material as Ansible variables (`fabric-vars.yaml`, from
`fabric-network-builder ansible-vars`). mars's `ansible-playbook` takes no
`-e`, and the material holds private keys, so it is mounted at run time and
never written to the checkout. Ansible reads the `.yaml` files here as vars of
the `all` group and skips this file.
