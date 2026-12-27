include "root" {
  path = find_in_parent_folders()
}

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

dependency "vault" {
  config_path  = "../vault"
  skip_outputs = true
}

dependency "external-secrets" {
  config_path  = "../external-secrets"
  skip_outputs = true
}

inputs = {
  # Seeds the images only when the deployment is first created. After that
  # the images are ignore_changes (CI_SETS_IMAGE) and priority-pass's own CI
  # sets them: GitHub `build-and-deploy.yml` builds, then starts the manual
  # Woodpecker deploy on repo 589. Nothing bumps this value.
  image_tag = "63e118c3"
}
