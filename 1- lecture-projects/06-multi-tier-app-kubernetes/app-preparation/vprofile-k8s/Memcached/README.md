# VProfile on Kubernetes --- Memcached Phase

## 1. Purpose

This document records the migration of the Memcached component from the
original VProfile Docker Compose application to Kubernetes.

Memcached is an in-memory cache. It does not need a PersistentVolume for
ordinary cache data because entries are temporary and can be recreated
by the application.

## 2. Original Docker Compose configuration

``` yaml
mc01:
  image: memcached:1.6-alpine
  command: memcached -m 128 -c 1024 -t 4 -l 0.0.0.0
```

  -----------------------------------------------------------------------
  Option                              Meaning
  ----------------------------------- -----------------------------------
  `-m 128`                            Up to 128 MB for item storage; not
                                      the process's total memory
                                      requirement.

  `-c 1024`                           Maximum simultaneous connections.

  `-t 4`                              Number of worker threads.

  `-l 0.0.0.0`                        Listen on all container network
                                      interfaces.

  `11211`                             Default Memcached TCP port.
  -----------------------------------------------------------------------

## 3. Kubernetes architecture

This phase uses two resources:

-   **Deployment:** manages the Memcached pod and desired replica count.
-   **ClusterIP Service (`mc01`):** provides a stable internal DNS name
    and virtual IP.

The application can connect using `mc01:11211` because it will run in
the same `vprofile` namespace. The fully qualified DNS name is
`mc01.vprofile.svc.cluster.local`.

Memcached is internal-only; it does not need a NodePort or LoadBalancer
Service.

## 4. Deployment manifest

File: `memcached-deployment.yaml`

``` yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: memcached
  namespace: vprofile
  labels:
    app: memcached
spec:
  replicas: 1
  selector:
    matchLabels:
      app: memcached
  template:
    metadata:
      labels:
        app: memcached
    spec:
      containers:
        - name: memcached
          image: memcached:1.6-alpine
          imagePullPolicy: IfNotPresent
          args:
            - "-m"
            - "128"
            - "-c"
            - "1024"
            - "-t"
            - "4"
            - "-l"
            - "0.0.0.0"
          ports:
            - name: memcached
              containerPort: 11211
              protocol: TCP
          resources:
            requests:
              cpu: 100m
              memory: 64Mi
            limits:
              cpu: 500m
              memory: 192Mi
          startupProbe:
            tcpSocket:
              port: 11211
            periodSeconds: 5
            failureThreshold: 12
          readinessProbe:
            tcpSocket:
              port: 11211
            periodSeconds: 10
            timeoutSeconds: 3
          livenessProbe:
            tcpSocket:
              port: 11211
            periodSeconds: 20
            timeoutSeconds: 3
```

### Deployment settings

-   `replicas: 1`: one Memcached instance. This is not a distributed or
    replicated cache.
-   `selector.matchLabels` and pod-template labels: connect the
    Deployment to the pods it manages.
-   `image`: official Memcached 1.6 Alpine image.
-   `args`: passes the original Memcached runtime options.
-   `containerPort`: documents the container listening port; it does not
    expose the port outside the cluster.
-   `resources.requests`: resources Kubernetes uses when scheduling the
    pod.
-   `resources.limits`: caps container CPU and memory.
-   `startupProbe`: allows startup time before other probes are
    evaluated.
-   `readinessProbe`: determines whether the pod should receive Service
    traffic.
-   `livenessProbe`: restarts the container if its TCP listener
    repeatedly fails the check.

The TCP probes only confirm that a process is listening on port 11211.
They do not validate every Memcached command. The `192Mi` memory limit
should be monitored under realistic workload because `-m 128` does not
include all process and connection overhead.

## 5. Service manifest

File: `memcached-service.yaml`

``` yaml
apiVersion: v1
kind: Service
metadata:
  name: mc01
  namespace: vprofile
  labels:
    app: memcached
spec:
  type: ClusterIP
  selector:
    app: memcached
  ports:
    - name: memcached
      port: 11211
      targetPort: 11211
      protocol: TCP
```

### Service settings

-   `type: ClusterIP`: exposes the Service only inside the Kubernetes
    cluster.
-   `selector`: selects pods labelled `app: memcached`.
-   `port`: port clients use on the Service.
-   `targetPort`: port on the selected Memcached pod.
-   `protocol: TCP`: Memcached client traffic uses TCP.

## 6. Apply the resources

``` bash
kubectl apply -f memcached-deployment.yaml
kubectl apply -f memcached-service.yaml
```

## 7. Validation

Check the Deployment and pod:

``` bash
kubectl get deployment memcached -n vprofile
kubectl get pods -n vprofile -l app=memcached -o wide
kubectl describe pod -l app=memcached -n vprofile
```

Expected pod state:

``` text
READY   STATUS    RESTARTS
1/1     Running   0
```

Check the Service and its endpoints:

``` bash
kubectl get svc mc01 -n vprofile
kubectl get endpointslice   -l kubernetes.io/service-name=mc01   -n vprofile
```

View logs:

``` bash
kubectl logs deployment/memcached -n vprofile --tail=50
```

Memcached can produce little or no output during normal operation. Empty
logs alone do not indicate failure; check pod status and test the
protocol.

### Test from inside the cluster

Start a temporary BusyBox pod:

``` bash
kubectl run memcached-test   --image=busybox:1.36   --restart=Never   -n vprofile   --rm -it   -- sh
```

Inside the pod, test the version command:

``` sh
printf 'version\r\n' | nc -w 2 mc01 11211
```

Expected response resembles:

``` text
VERSION 1.6.x
```

Test storing and retrieving a value:

``` sh
printf 'set testkey 0 60 5\r\nhello\r\n' | nc -w 2 mc01 11211
printf 'get testkey\r\n' | nc -w 2 mc01 11211
```

Expected response:

``` text
STORED
VALUE testkey 0 5
hello
END
```

Exit the temporary shell with `exit`. The test pod is removed by `--rm`
when the session exits.

## 8. Observed cluster information

The following output was shared during this phase.

Service:

``` text
NAME   TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)
mc01   ClusterIP   10.233.31.77   <none>        11211/TCP
```

EndpointSlice:

``` text
NAME         ADDRESSTYPE   PORTS   ENDPOINTS
mc01-rdmmz   IPv4          11211   10.245.0.94
```

This confirms that the Service exists and an endpoint was registered for
it.

A `kubectl logs` attempt also returned a DNS timeout while resolving the
Kubernetes API endpoint `k8s-stg.aic.gov.eg` through DNS server
`10.255.255.254`. This is a client-to-API connectivity/DNS issue, not
evidence of a Memcached application failure. If it recurs, troubleshoot
workstation DNS and API endpoint reachability separately.

## 9. Design and operational notes

1.  Memcached is ephemeral; do not attach a PersistentVolume for
    ordinary cache data.
2.  The Service name `mc01` preserves the original Compose service name
    as the application-facing hostname.
3.  The Deployment name is `memcached`; Kubernetes resource names do not
    need to match Compose service names.
4.  One replica does not provide cache replication or failover. If the
    pod is recreated, cached entries are lost.
5.  Do not expose Memcached publicly. Keep it accessible only to
    workloads that need it.
6.  Monitor restarts, CPU, memory, connection count, and cache hit/miss
    behavior after application integration.
7.  TCP probes are basic availability checks; the protocol test is a
    stronger functional check.

## 10. Phase completion checklist

-   [x] Memcached Deployment and Service manifests defined.
-   [x] Service `mc01` created.
-   [x] EndpointSlice showed backend `10.245.0.94:11211`.
-   [ ] Confirm Deployment has the desired available replica.
-   [ ] Confirm pod is `Running` and `Ready`.
-   [ ] Run the `version` protocol test from a temporary pod.
-   [ ] Run the set/get protocol test from a temporary pod.

Complete the remaining checks before treating this phase as fully
validated and moving on to RabbitMQ.
