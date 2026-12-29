# Wrongmove — adding a user

Wrongmove (`wrongmove.viktorbarzin.me`) signs everyone in through Authentik.
`module.wrongmove` in `stacks/real-estate-crawler/wrongmove.tf` owns the
application and its three groups: **Wrongmove Users**, **Wrongmove Admins** and
**Wrongmove Agents**.

## Someone new

Nothing to do. Sign-up files an access request (`signup_mode = "request"`), and
the app approves it at once (`ACCESS_APPROVAL = "auto"`), so the new account is
a member straight away.

## Someone who already has an Authentik account

Signing in to Wrongmove from an account in none of its groups reaches the app's
`/pending` page and files an access request, which the app also approves at
once. An admin approves on `/admin/requests` any request that automatic approval
could not.

To add someone by hand instead:

```sh
.claude/scripts/authentik-invite.sh assign <username> "Wrongmove Users"
```

## Related

- Stack: `stacks/real-estate-crawler/wrongmove.tf` and `authentik.tf`
- Module: `modules/kubernetes/tanstack_app/README.md` (`signup_mode`,
  `existing_account_state_prefix`)
- Groups: `docs/architecture/authentication.md`
