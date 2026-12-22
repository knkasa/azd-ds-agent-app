@export()
func healthProbes(port int, path string) array => [
  {
    type: 'Startup'
    httpGet: { port: port, path: path, scheme: 'HTTP' }
    initialDelaySeconds: 1
    periodSeconds: 5
    timeoutSeconds: 3
    failureThreshold: 10
  }
  {
    type: 'Readiness'
    httpGet: { port: port, path: path, scheme: 'HTTP' }
    periodSeconds: 10
    timeoutSeconds: 3
    failureThreshold: 3
  }
  {
    type: 'Liveness'
    httpGet: { port: port, path: path, scheme: 'HTTP' }
    initialDelaySeconds: 10
    periodSeconds: 30
    timeoutSeconds: 3
    failureThreshold: 3
  }
]

@export()
func replicaScale(minimum int, maximum int) object => {
  minReplicas: minimum >= 0 && minimum <= maximum && maximum >= 1 && maximum <= 2
    ? minimum
    : fail('Container replica counts must satisfy 0 <= min <= max <= 2 and max >= 1.')
  maxReplicas: maximum
  rules: [
    {
      name: 'http'
      http: {
        metadata: {
          concurrentRequests: '10'
        }
      }
    }
  ]
}