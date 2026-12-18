EXTRA_VARS="{
  'instruction': 'application_deploy',
  'options': ['install'],
  'target_datacenters': ['dc1'],
  'application_name': 'syngx',
  'vault_role_id': 'b6c7f625-0b64-67b6-8bdc-1a79de7b3bca',
  'vault_secret_id': '32434e39-1f65-1f34-1b8d-c3937befc743'
}
"

ansible-playbook ../../k8s-application-layer/playbooks/deploy-application.yml \
  -i ../../k8s-application-layer/inventory/app/hosts \
  -e "$EXTRA_VARS"