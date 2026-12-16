output "gateway_name" {
  description = "Name of the rendered platform Gateway resource."
  value       = local.gateway_name
}

output "gateway_namespace" {
  description = "Namespace where the platform Gateway lives."
  value       = kubernetes_namespace_v1.this.metadata[0].name
}

output "hostnames" {
  description = "The HTTPS listeners rendered on the Gateway, as given: one per entry {name, hostname, cert_secret_name}; each hostname is the DNS name of the listener's cert-manager Certificate."
  value       = var.hostnames
}
