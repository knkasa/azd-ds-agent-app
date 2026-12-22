// Fixed role prefixes plus the SAME deterministic token in provisioning and service deploys.
@export()
func resourceNames(token string) object => {
  registry: 'acr${token}'
  storage: 'st${token}'
  search: 'search-${token}'
  foundry: 'ai-${token}'
  project: 'project-${token}'
  searchConnection: 'search-${token}'
  workspace: 'logs-${token}'
  managedEnvironment: 'cae-${token}'
  backendIdentity: 'id-backend-${token}'
  frontendIdentity: 'id-frontend-${token}'
  backend: 'ca-backend-${token}'
  frontend: 'ca-frontend-${token}'
  documents: 'documents-${token}'
}

@export()
func operatorCidr(value string) string => !contains(value, ':') && contains(value, '/') && parseCidr(value).cidr > 0
  ? '${parseCidr(value).network}/${parseCidr(value).cidr}'
  : fail('allowedFrontendIpCidr must be a nonempty IPv4 CIDR with prefix 1..32, not an unrestricted /0.')