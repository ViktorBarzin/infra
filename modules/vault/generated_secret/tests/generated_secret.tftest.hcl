# tofu test, offline apart from the random provider download. From the
# module directory: tofu init -backend=false && tofu test
# Vault and Kubernetes are mocked; random runs for real, since the module's
# values are ephemeral and never reach the mocks' state.
mock_provider "vault" {}
mock_provider "kubernetes" {}

variables {
  path = "generated/demo/app"
  keys = { token = {}, cookie = { length = 48, special = true } }
}

run "writes_write_only_without_read_back" {
  command = apply
  assert {
    condition     = vault_kv_secret_v2.this.mount == "secret" && vault_kv_secret_v2.this.name == "generated/demo/app"
    error_message = "the module writes secret/<path>"
  }
  assert {
    condition     = vault_kv_secret_v2.this.disable_read && vault_kv_secret_v2.this.data_json_wo_version == 1
    error_message = "the write is versioned and never read back"
  }
  assert {
    condition     = vault_kv_secret_v2.this.data_json_wo == null
    error_message = "the state must not hold the generated values"
  }
  assert {
    condition     = length(kubernetes_manifest.external_secret) == 0 && output.secret_name == null
    error_message = "no ExternalSecret without external_secret"
  }
}

run "shadow_external_secret" {
  command = apply
  variables {
    external_secret = { namespace = "demo", name = "app", adopt = false }
  }
  assert {
    condition     = kubernetes_manifest.external_secret[0].manifest.metadata.name == "app-eso-check" && kubernetes_manifest.external_secret[0].manifest.spec.target.name == "app-eso-check"
    error_message = "adopt = false writes the shadow Secret <name>-eso-check"
  }
  assert {
    condition     = kubernetes_manifest.external_secret[0].manifest.spec.dataFrom[0].extract.key == "generated/demo/app"
    error_message = "the ExternalSecret copies the whole path"
  }
  assert {
    condition     = !contains(keys(kubernetes_manifest.external_secret[0].manifest.spec.target.template), "data")
    error_message = "without template_data the Secret holds only the generated keys"
  }
}

run "adopted_external_secret" {
  command = apply
  variables {
    wo_version      = 2
    external_secret = { namespace = "demo", name = "app", template_data = { USER = "admin" } }
  }
  assert {
    condition     = output.secret_name == "app" && kubernetes_manifest.external_secret[0].manifest.spec.target.creationPolicy == "Owner"
    error_message = "adopt defaults to true and owns the Secret <name>"
  }
  assert {
    condition     = kubernetes_manifest.external_secret[0].manifest.spec.target.template.data.USER == "admin" && kubernetes_manifest.external_secret[0].manifest.spec.target.template.mergePolicy == "Merge"
    error_message = "template_data is merged next to the generated keys"
  }
  assert {
    condition     = kubernetes_manifest.external_secret[0].manifest.metadata.annotations["force-sync"] == "2" && vault_kv_secret_v2.this.data_json_wo_version == 2
    error_message = "a version bump rewrites Vault and makes ESO sync at once"
  }
}

run "seed_with_the_same_keys" {
  command = apply
  variables {
    seed = { token = "current-token", cookie = "current-cookie" }
  }
  assert {
    condition     = vault_kv_secret_v2.this.data_json_wo == null
    error_message = "the seed does not reach the state either"
  }
}

run "seed_with_other_keys_fails" {
  command = plan
  variables {
    seed = { token = "current-token" }
  }
  expect_failures = [vault_kv_secret_v2.this]
}

run "path_outside_generated_fails" {
  command = plan
  variables {
    path = "platform"
  }
  expect_failures = [var.path]
}
