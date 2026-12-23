# Quickstart: Viber messaging

Prerequisites: Viktor's Vault login, the Proxmox token in `secret/viktor`, VM 300 running, Viktor's account linked in Viber on VM 300.

| Step | Command | Expect |
|---|---|---|
| Install or upgrade the relay | `ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml`, then `python scripts/viber-relay-deploy.py update` | the playbook reports ok or changed per task; update prints each step's result |
| Read | `homelab message read --via viber --to "<notes chat>" --limit 5` | 5 lines, oldest first; `waking Viber` first when Viber was closed |
| Chats | `homelab message contacts --via viber --search ta` | matching chat names |
| Send text | `homelab message send --via viber --to "<test chat>" "test from the relay"` | `sent to <test chat>`; the message shows on the phone |
| Send a file | `homelab message send --via viber --to "<test chat>" --file ~/photo.jpg "caption"` | `sent to <test chat>` |
| Wrong token | `curl -s -o /dev/null -w '%{http_code}' http://192.168.1.230:8765/status` | `401` |
| Idle | wait 31 min, then `homelab message read ...` | `waking Viber`, then the lines |
| Reboot | reboot VM 300, then read | lines, nobody at the VM |
