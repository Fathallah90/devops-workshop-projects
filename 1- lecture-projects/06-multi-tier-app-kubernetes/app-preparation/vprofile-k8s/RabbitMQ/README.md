# VProfile Kubernetes Migration --- RabbitMQ

## 1. Overview

This document records the RabbitMQ phase of migrating the VProfile
application from Docker Compose to Kubernetes.

The goal of this phase was to deploy a **fresh RabbitMQ instance** in
the `vprofile` namespace, initialize the `test` user and `/` virtual
host, and provide stable in-cluster connectivity for the VProfile
application.

The RabbitMQ pod initially remained in `ContainerCreating` because its
NFS-backed PersistentVolume could not be mounted on one worker node.
After moving the pod to another worker node, the mount issue disappeared
and the pod was able to proceed. This was a node-specific storage/mount
issue, not a RabbitMQ configuration or credential issue.

> Important: This document records the configuration and troubleshooting
> outcome. Where command output was not supplied, validation is listed
> as a command to run rather than claimed as independently verified.

## 2. Target architecture

  -----------------------------------------------------------------------
  Component               Kubernetes resource     Purpose
  ----------------------- ----------------------- -----------------------
  RabbitMQ broker         StatefulSet `rabbitmq`  Stable broker pod
                                                  identity

  RabbitMQ pod            `rabbitmq-0`            Single broker instance

  Persistent storage      PVC `rabbitmq-data`     Broker data at
                                                  `/var/lib/rabbitmq`

  StatefulSet network     Headless Service        Stable pod DNS
  identity                `rabbitmq-headless`     

  Application             ClusterIP Service       AMQP and management
  connectivity            `rmq01`                 ports

  Credentials             Secret                  Stores the broker
                          `rabbitmq-secret`       password
  -----------------------------------------------------------------------

### Connection details

  Purpose                  In-cluster address                      Port
  ------------------------ ------------------------------------ -------
  AMQP                     `rmq01.vprofile.svc.cluster.local`      5672
  Management HTTP API/UI   `rmq01.vprofile.svc.cluster.local`     15672

Within the same namespace, the application can use the short hostname
`rmq01`.

The management port is exposed only through a ClusterIP Service. It is
not directly exposed outside the cluster.

## 3. Original Docker Compose configuration

The original Compose service used:

-   Image: `rabbitmq:3.13-management`
-   Hostname/service name: `rmq01`
-   Default username: `test`
-   Default virtual host: `/`
-   Password supplied through a Compose secret
-   Data directory: `/var/lib/rabbitmq`
-   Health check: `rabbitmq-diagnostics -q ping`

The Kubernetes implementation preserves these core settings.

## 4. Prerequisites

The deployment uses:

-   Namespace: `vprofile`
-   StorageClass: `vprofile-nfs-retain`
-   Storage request: `10Gi`
-   RabbitMQ image: `rabbitmq:3.13-management`

The StorageClass uses the cluster's NFS subdirectory external
provisioner. The PVC was successfully provisioned and reached `Bound`.

### 4.1 RabbitMQ Secret

The Secret is named `rabbitmq-secret` and contains the key
`rabbitmq-password`.

A strong random password was generated locally and applied without
printing it:

``` bash
umask 077
openssl rand -base64 32 > rabbitmq-password.txt

kubectl create secret generic rabbitmq-secret \
  --namespace vprofile \
  --from-file=rabbitmq-password=./rabbitmq-password.txt \
  --dry-run=client -o yaml | kubectl apply -f -
```

Inspect metadata without displaying the secret value:

``` bash
kubectl describe secret rabbitmq-secret -n vprofile
```

Keep `rabbitmq-password.txt` in a secure location and do not commit it
to Git. The same password will be needed when configuring the VProfile
application.

### 4.2 PersistentVolumeClaim

File: `rabbitmq-pvc.yaml`

``` yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: rabbitmq-data
  namespace: vprofile
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: vprofile-nfs-retain
  resources:
    requests:
      storage: 10Gi
```

Apply and verify:

``` bash
kubectl apply -f rabbitmq-pvc.yaml
kubectl get pvc rabbitmq-data -n vprofile
```

Expected status: `Bound`.

The claim uses `ReadWriteOnce` and is intended for this single RabbitMQ
pod. `ReadWriteOnce` describes Kubernetes volume access semantics; it
does not itself provide RabbitMQ clustering or high availability.

### 4.3 Headless Service

File: `rabbitmq-headless-service.yaml`

``` yaml
apiVersion: v1
kind: Service
metadata:
  name: rabbitmq-headless
  namespace: vprofile
  labels:
    app: rabbitmq
spec:
  clusterIP: None
  selector:
    app: rabbitmq
  ports:
    - name: amqp
      port: 5672
      targetPort: 5672
    - name: management
      port: 15672
      targetPort: 15672
```

Apply:

``` bash
kubectl apply -f rabbitmq-headless-service.yaml
```

This headless Service is the governing Service referenced by the
StatefulSet. It provides stable network identity for StatefulSet pods.

## 5. RabbitMQ StatefulSet

File: `rabbitmq-statefulset.yaml`

``` yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: rabbitmq
  namespace: vprofile
  labels:
    app: rabbitmq
spec:
  serviceName: rabbitmq-headless
  replicas: 1

  selector:
    matchLabels:
      app: rabbitmq

  template:
    metadata:
      labels:
        app: rabbitmq

    spec:
      terminationGracePeriodSeconds: 60

      containers:
        - name: rabbitmq
          image: rabbitmq:3.13-management
          imagePullPolicy: IfNotPresent

          ports:
            - name: amqp
              containerPort: 5672
              protocol: TCP

            - name: management
              containerPort: 15672
              protocol: TCP

          env:
            - name: RABBITMQ_DEFAULT_USER
              value: "test"

            - name: RABBITMQ_DEFAULT_PASS
              valueFrom:
                secretKeyRef:
                  name: rabbitmq-secret
                  key: rabbitmq-password

            - name: RABBITMQ_DEFAULT_VHOST
              value: "/"

          volumeMounts:
            - name: rabbitmq-storage
              mountPath: /var/lib/rabbitmq

          resources:
            requests:
              cpu: 250m
              memory: 512Mi
            limits:
              cpu: "1"
              memory: 1Gi

          startupProbe:
            exec:
              command:
                - rabbitmq-diagnostics
                - -q
                - ping
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 30

          readinessProbe:
            exec:
              command:
                - rabbitmq-diagnostics
                - -q
                - check_running
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 3

          livenessProbe:
            exec:
              command:
                - rabbitmq-diagnostics
                - -q
                - ping
            periodSeconds: 20
            timeoutSeconds: 5
            failureThreshold: 6

      volumes:
        - name: rabbitmq-storage
          persistentVolumeClaim:
            claimName: rabbitmq-data
```

Apply and monitor:

``` bash
kubectl apply -f rabbitmq-statefulset.yaml
kubectl get pods -n vprofile -w
```

Expected pod name: `rabbitmq-0`.

### 5.1 Key configuration explanations

  -----------------------------------------------------------------------
  Setting                             Explanation
  ----------------------------------- -----------------------------------
  `StatefulSet`                       Provides a stable pod identity and
                                      persistent storage association.

  `replicas: 1`                       Runs one broker instance; this is
                                      not a RabbitMQ cluster.

  `serviceName`                       References the headless Service
                                      that governs the StatefulSet's
                                      network identity.

  `RABBITMQ_DEFAULT_USER`             Initializes the `test` user on a
                                      fresh data directory.

  `RABBITMQ_DEFAULT_PASS`             Reads the password from the
                                      Kubernetes Secret.

  `RABBITMQ_DEFAULT_VHOST`            Initializes the `/` virtual host.

  `/var/lib/rabbitmq`                 Stores RabbitMQ's persistent broker
                                      data.

  `startupProbe`                      Gives RabbitMQ time to initialize
                                      before liveness/readiness checks
                                      take effect.

  `readinessProbe`                    Checks whether the RabbitMQ
                                      application is running and ready.

  `livenessProbe`                     Detects a broker process that no
                                      longer responds to diagnostics.

  Resource requests/limits            Establish initial CPU and memory
                                      scheduling and usage boundaries.
  -----------------------------------------------------------------------

**Fresh initialization behavior:** RabbitMQ's default-user and
default-vhost environment variables are used when the broker initializes
an empty data directory. Changing the Kubernetes Secret after the broker
has initialized does not automatically change the password stored inside
RabbitMQ. Update broker credentials deliberately if the password must
change.

## 6. Application-facing Service

File: `rabbitmq-service.yaml`

``` yaml
apiVersion: v1
kind: Service
metadata:
  name: rmq01
  namespace: vprofile
  labels:
    app: rabbitmq
spec:
  type: ClusterIP
  selector:
    app: rabbitmq
  ports:
    - name: amqp
      port: 5672
      targetPort: 5672
      protocol: TCP

    - name: management
      port: 15672
      targetPort: 15672
      protocol: TCP
```

Apply:

``` bash
kubectl apply -f rabbitmq-service.yaml
```

The Service selects pods labelled `app: rabbitmq`. The VProfile
application should use:

-   Broker host: `rmq01`
-   AMQP port: `5672`
-   Username: `test`
-   Password: the value stored in `rabbitmq-secret`
-   Virtual host: `/`

Do not configure the application to use the pod IP; use the Service DNS
name.

## 7. Troubleshooting: ContainerCreating and NFS mount failure

### 7.1 Initial symptoms

The RabbitMQ pod remained in `ContainerCreating`:

``` text
NAME         READY   STATUS              RESTARTS
rabbitmq-0   0/1     ContainerCreating   0
```

`kubectl describe pod rabbitmq-0 -n vprofile` showed:

-   The pod was scheduled on a worker node.
-   Container ID was empty.
-   Pod IP was empty.
-   The container state was `Waiting`, reason `ContainerCreating`.
-   No RabbitMQ logs were available because the container had not
    started.

### 7.2 Event that identified the problem

The namespace events included a `FailedMount` warning:

``` text
MountVolume.SetUp failed for volume
"pvc-d9e91b00-c4dc-4394-a6b4-05e3c42007c8" :
mount failed: exit status 32
```

This established that Kubernetes could not mount the RabbitMQ NFS-backed
PersistentVolume on the originally selected worker. RabbitMQ had not yet
started, so this was not an application initialization or credential
failure.

### 7.3 Resolution

The issue was specific to the original worker node. After the RabbitMQ
pod was moved to another worker node, the mount problem disappeared.

The key lesson is to inspect the full `FailedMount` event and node-level
storage access before repeatedly deleting and recreating the
StatefulSet. Recreating the pod on a worker with the same mount problem
will not fix the underlying issue.

Useful commands:

``` bash
kubectl describe pod rabbitmq-0 -n vprofile

kubectl get events -n vprofile \
  --sort-by=.metadata.creationTimestamp

kubectl get pod rabbitmq-0 -n vprofile -o wide

kubectl get pv pvc-d9e91b00-c4dc-4394-a6b4-05e3c42007c8 -o yaml
```

For node-level checks, inspect NFS reachability and mount support on the
worker:

``` bash
nc -zv <NFS_SERVER_IP> 2049
which mount.nfs
```

On Ubuntu workers, the NFS client utilities are provided by
`nfs-common`.

### 7.4 Storage considerations

The PVC uses the `vprofile-nfs-retain` StorageClass. Its Kubernetes PV
reclaim policy is `Retain`, but the NFS provisioner's own
deletion/archive behavior is configured separately. Do not assume that
the NFS directory is protected solely by the PV reclaim policy; verify
the provisioner configuration and test recovery/backup procedures.

NFS can be acceptable for a lab deployment, but RabbitMQ is sensitive to
storage latency and filesystem behavior. For production, validate the
supported filesystem and storage architecture, monitor disk latency and
broker alarms, and prefer an appropriately tested block-storage solution
where practical.

## 8. Validation commands

### Kubernetes resource status

``` bash
kubectl get statefulset,pods,svc,pvc -n vprofile
```

Check pod placement:

``` bash
kubectl get pod rabbitmq-0 -n vprofile -o wide
```

Check logs after the container starts:

``` bash
kubectl logs rabbitmq-0 -n vprofile --tail=100
```

Check the application-facing Service endpoints:

``` bash
kubectl get endpointslice \
  -l kubernetes.io/service-name=rmq01 \
  -n vprofile
```

### Verify RabbitMQ user

``` bash
kubectl exec rabbitmq-0 -n vprofile -- \
  rabbitmqctl list_users
```

Expected to include the `test` user. The default user normally has the
`administrator` tag.

### Verify virtual host

``` bash
kubectl exec rabbitmq-0 -n vprofile -- \
  rabbitmqctl list_vhosts
```

Expected to include:

``` text
/
```

### Verify broker status

``` bash
kubectl exec rabbitmq-0 -n vprofile -- \
  rabbitmq-diagnostics -q ping

kubectl exec rabbitmq-0 -n vprofile -- \
  rabbitmq-diagnostics -q check_running
```

### Verify listeners

``` bash
kubectl exec rabbitmq-0 -n vprofile -- \
  rabbitmq-diagnostics listeners
```

Expected listeners include AMQP on port `5672` and the management HTTP
interface on port `15672`.

### Optional management UI access

For temporary access from an administrator workstation:

``` bash
kubectl port-forward -n vprofile svc/rmq01 15672:15672
```

Then browse to:

`http://localhost:15672`

Sign in with username `test` and the password stored securely in
`rabbitmq-password.txt`.

Stop port forwarding with `Ctrl+C`. Do not expose the management UI
publicly without authentication, network restrictions, and an
appropriate ingress/security design.

## 9. Important operational notes

1.  This deployment has one RabbitMQ replica. A StatefulSet alone does
    not provide broker clustering or high availability.
2.  The PVC persists broker data across pod restarts and rescheduling,
    provided the storage backend is available and mounts correctly.
3.  Do not delete the PVC when recreating the StatefulSet if broker data
    must be retained.
4.  Default-user initialization variables do not reset credentials on an
    already initialized data directory.
5.  Keep the RabbitMQ password out of manifests, Git, terminal
    transcripts, and README files.
6.  The management Service is ClusterIP-only; use controlled
    port-forwarding for temporary administration.
7.  Before production use, establish tested backups and recovery,
    monitor queue depth, disk alarms, memory, file descriptors, and
    broker health.

## 10. Completion checklist

Use this checklist to record final validation:

-   [x] `rabbitmq-secret` created with a stronger password.
-   [x] `rabbitmq-data` PVC provisioned and Bound.
-   [x] `rabbitmq-headless` Service created.
-   [x] RabbitMQ StatefulSet manifest applied.
-   [x] `FailedMount` issue traced to the original worker node.
-   [x] Moving the pod to another worker resolved the reported mount
    issue.
-   [ ] Confirm `rabbitmq-0` is `1/1 Running`.
-   [ ] Confirm `rmq01` Service has a ready EndpointSlice endpoint.
-   [ ] Confirm `test` user exists.
-   [ ] Confirm `/` virtual host exists.
-   [ ] Confirm AMQP and management listeners.
-   [ ] Confirm application connection settings and credentials in the
    next VProfile phase.

## 11. Next phase

After completing the remaining broker validation, proceed to the
VProfile application integration phase. Configure the application to use
the Kubernetes Service DNS name `rmq01`, AMQP port `5672`, username
`test`, the Secret-backed password, and virtual host `/`.
