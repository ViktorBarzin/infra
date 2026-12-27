# tofu test, offline (every provider mocked). From this directory:
#   tofu init -backend=false && tofu test
# Pool default gives up the cloud-lan addresses (Cloud spec 001-grants, I10,
# BD13), pool cloud-lan serves only managed namespaces and assigns nothing by
# itself, and an address a homelab Service holds is refused.
mock_provider "kubernetes" {}
mock_provider "helm" {}

variables {
  tier                = "0-core"
  cloud_lan_addresses = ["10.0.20.217", "10.0.20.218", "10.0.20.219", "10.0.20.220"]
  kube_config_path    = "/dev/null"
}

override_data {
  target = data.kubernetes_resources.managed_namespaces
  values = { objects = [{ metadata = { name = "p-demo" } }] }
}
override_module {
  target  = module.live_services
  outputs = { objects = { services = [] } }
}
override_data {
  target = data.kubernetes_resources.cloud_lan_pool_live
  values = { objects = [] }
}

run "no_cloud_lan_keeps_the_whole_range" {
  command = plan
  variables {
    cloud_lan_addresses = []
  }
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.220", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "with no cloud-lan address, pool default is as before"
  }
  assert {
    condition     = length(kubernetes_manifest.cloud_lan_pool) == 0 && length(kubernetes_manifest.cloud_lan_l2_advertisement) == 0 && length(module.live_services) == 0
    error_message = "no cloud-lan pool, advertisement or Service lookup with no address"
  }
}

run "default_pool_gives_up_the_cloud_lan_addresses" {
  command = plan
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.216", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "pool default ends before the cloud-lan addresses and keeps its IPv6 range"
  }
  assert {
    condition     = kubernetes_manifest.cloud_lan_pool[0].manifest.spec.addresses == ["10.0.20.217/32", "10.0.20.218/32", "10.0.20.219/32", "10.0.20.220/32"]
    error_message = "pool cloud-lan holds exactly the listed addresses"
  }
}

run "an_address_inside_the_range_splits_pool_default" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.213", "10.0.20.215", "10.0.20.217"]
  }
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.212", "10.0.20.214/32", "10.0.20.216/32", "10.0.20.218-10.0.20.220", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "pool default is the range around each cloud-lan address"
  }
}

run "cloud_lan_serves_only_managed_namespaces_on_request" {
  command = plan
  assert {
    condition     = kubernetes_manifest.cloud_lan_pool[0].manifest.spec.autoAssign == false
    error_message = "cloud-lan assigns no address unless a Service asks for it"
  }
  assert {
    condition     = kubernetes_manifest.cloud_lan_pool[0].manifest.spec.serviceAllocation.namespaceSelectors == [{ matchLabels = { "cloud.viktorbarzin.me/managed" = "true" } }]
    error_message = "only managed namespaces may use cloud-lan"
  }
  assert {
    condition     = kubernetes_manifest.cloud_lan_l2_advertisement[0].manifest.spec.ipAddressPools == ["cloud-lan"]
    error_message = "cloud-lan is announced on L2"
  }
}

run "a_managed_namespace_may_hold_a_cloud_lan_address" {
  command = plan
  override_module {
    target = module.live_services
    outputs = {
      objects = {
        services = [{
          metadata = { namespace = "p-demo", name = "app" }
          status   = { loadBalancer = { ingress = [{ ip = "10.0.20.217" }] } }
        }]
      }
    }
  }
  assert {
    condition     = length(local.cloud_lan_held_outside) == 0
    error_message = "A Service in a managed namespace holds cloud-lan addresses by design; only other namespaces count."
  }
}

run "an_address_a_homelab_service_holds_is_refused" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.207", "10.0.20.217"]
  }
  override_module {
    target = module.live_services
    outputs = {
      objects = {
        services = [{
          metadata = { namespace = "bite-to-watch", name = "go2rtc-lan" }
          status   = { loadBalancer = { ingress = [{ ip = "10.0.20.207" }] } }
        }]
      }
    }
  }
  expect_failures = [kubernetes_manifest.cloud_lan_pool]
}

run "a_service_with_no_address_yet_is_not_held" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.217"]
  }
  override_module {
    target = module.live_services
    outputs = {
      objects = {
        services = [{
          metadata = { namespace = "pending", name = "lb-without-address" }
          status   = { loadBalancer = { ingress = null } }
        }]
      }
    }
  }
  assert {
    condition     = length(local.cloud_lan_held_outside) == 0
    error_message = "A LoadBalancer Service with no address yet must not fail the plan or count as holding an address."
  }
}

run "an_address_outside_the_range_is_refused" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.230"]
  }
  expect_failures = [var.cloud_lan_addresses]
}

# A removal takes two applies (review round 2): MetalLB refuses two pools with
# one address, and pool default is written before pool cloud-lan. So an
# address the live cloud-lan pool still holds stays out of pool default until
# the apply that shrinks cloud-lan has run.
run "a_removed_address_stays_out_of_default_while_cloud_lan_holds_it" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.217", "10.0.20.218", "10.0.20.219"]
  }
  override_data {
    target = data.kubernetes_resources.cloud_lan_pool_live
    values = { objects = [{ spec = { addresses = ["10.0.20.217/32", "10.0.20.218/32", "10.0.20.219/32", "10.0.20.220/32"] } }] }
  }
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.216", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "the first apply leaves pool default as it is, so it never overlaps the live cloud-lan pool"
  }
  assert {
    condition     = kubernetes_manifest.cloud_lan_pool[0].manifest.spec.addresses == ["10.0.20.217/32", "10.0.20.218/32", "10.0.20.219/32"]
    error_message = "the first apply shrinks pool cloud-lan"
  }
}

run "the_next_apply_returns_the_removed_address_to_default" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.217", "10.0.20.218", "10.0.20.219"]
  }
  override_data {
    target = data.kubernetes_resources.cloud_lan_pool_live
    values = { objects = [{ spec = { addresses = ["10.0.20.217/32", "10.0.20.218/32", "10.0.20.219/32"] } }] }
  }
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.216", "10.0.20.220/32", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "once cloud-lan let go of 10.0.20.220, pool default takes it back"
  }
}

run "removing_every_address_deletes_cloud_lan_before_default_grows" {
  command = plan
  variables {
    cloud_lan_addresses = []
  }
  override_data {
    target = data.kubernetes_resources.cloud_lan_pool_live
    values = { objects = [{ spec = { addresses = ["10.0.20.217/32", "10.0.20.218/32", "10.0.20.219/32", "10.0.20.220/32"] } }] }
  }
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.216", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "pool default keeps out the live pool's addresses while pool cloud-lan is deleted"
  }
  assert {
    condition     = length(kubernetes_manifest.cloud_lan_pool) == 0
    error_message = "pool cloud-lan is deleted in the first apply"
  }
}

run "an_address_added_and_one_removed_in_one_change" {
  command = plan
  variables {
    cloud_lan_addresses = ["10.0.20.216", "10.0.20.217"]
  }
  override_data {
    target = data.kubernetes_resources.cloud_lan_pool_live
    values = { objects = [{ spec = { addresses = ["10.0.20.217/32", "10.0.20.220/32"] } }] }
  }
  assert {
    condition     = kubernetes_manifest.ip_address_pool.manifest.spec.addresses == ["10.0.20.200-10.0.20.215", "10.0.20.218-10.0.20.219", "2001:470:5a7f:20::200-2001:470:5a7f:20::220"]
    error_message = "pool default gives up the new address at once and takes the removed one back only later"
  }
}
