# VProfile on Kubernetes --- Database Phase

## 1. Scope

This document records the database portion of the VProfile Docker
Compose to Kubernetes migration.

The goal of this phase was to deploy MySQL in the `vprofile` namespace,
provide persistent storage, supply the initial SQL dump, and expose
MySQL through an internal Kubernetes Service.

**Database components covered:**

-   Kubernetes namespace: `vprofile`
-   StorageClass: `vprofile-nfs-retain`
-   PersistentVolumeClaim: `mysql-data`
-   Secret: `mysql-secret`
-   ConfigMap: `mysql-init-sql`
-   StatefulSet: `mysql`
-   Headless Service: `db01`
-   MySQL image: `mysql:8.0.33`
-   Database: `accounts`

This document covers only the database phase. Memcached, RabbitMQ, the
VProfile application, NGINX, and Ingress are outside its scope.

------------------------------------------------------------------------

## 2. Architecture and request flow

The database resources work together as follows:

``` text
                         Namespace: vprofile

  mysql-secret --------------------> MySQL environment variables
       |                                  |
       |                                  v
       |                            MySQL StatefulSet
       |                               mysql-0
       |                                  |
  mysql-init-sql ---> mounted SQL file    |
       |               at                 |
       +----> /docker-entrypoint-initdb.d/db_backup.sql
                                          |
  mysql-data PVC -------------------------+
       |                                  |
       v                                  v
  Persistent database files         MySQL listens on 3306
                                          |
                                          v
                                Headless Service: db01
                                          |
                                          v
                                  db01:3306 in-cluster
```

The Secret provides credentials, the ConfigMap provides the
initialization SQL file, and the PVC stores database files independently
of the Pod lifecycle. The Service gives other Pods a stable DNS
endpoint.

------------------------------------------------------------------------

## 3. Create the namespace

A namespace provides logical separation for the application's Kubernetes
resources.

`namespace.yaml`:

``` yaml
apiVersion: v1
kind: Namespace
metadata:
  name: vprofile
```

Apply and verify:

``` bash
kubectl apply -f namespace.yaml
kubectl get namespace vprofile
```

All database resources in this phase were created in this namespace.

------------------------------------------------------------------------

## 4. Create a StorageClass with Retain reclaim policy

The cluster already had an NFS dynamic provisioner and a default
StorageClass named `nfs-client`. Its reclaim policy was `Delete`.

For database storage, a separate StorageClass was created so that
dynamically provisioned PVs use `Retain` as their Kubernetes reclaim
policy.

`vprofile-storageclass.yaml`:

``` yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: vprofile-nfs-retain

provisioner: cluster.local/nfs-subdir-external-provisioner

parameters:
  archiveOnDelete: "false"
  onDelete: "Delete"
  pathPattern: "${.PVC.namespace}-${.PVC.name}"

allowVolumeExpansion: true

mountOptions:
  - nfsvers=4.1
  - hard
  - sync
  - timeo=600
  - nosharecache
  - nconnect=4
  - nofail
  - retrans=2
  - rsize=1048576
  - wsize=1048576

reclaimPolicy: Retain
volumeBindingMode: Immediate
```

Apply and inspect:

``` bash
kubectl apply -f vprofile-storageclass.yaml
kubectl describe storageclass vprofile-nfs-retain
kubectl get storageclass
```

### Important storage-retention distinction

There are two separate settings here:

-   `reclaimPolicy: Retain` is the Kubernetes PV reclaim policy. When a
    PVC is deleted, Kubernetes retains the PV instead of automatically
    making it available for normal reclamation.
-   `onDelete` and `archiveOnDelete` are parameters interpreted by the
    NFS subdirectory provisioner when it handles a provisioned
    directory.

The StorageClass above intentionally preserves the values requested
during setup, including `onDelete: "Delete"`. Do not assume that
`Retain` alone guarantees the NFS directory can never be deleted by
every provisioner cleanup path. Before relying on this for production
database protection, verify the installed provisioner version and its
deletion behavior. Test PVC deletion and recovery with disposable data,
and maintain independent database backups.

`Retain` is not a backup.

------------------------------------------------------------------------

## 5. Create the MySQL PersistentVolumeClaim

A PersistentVolumeClaim (PVC) is a request for storage. The PVC asks
Kubernetes for 20 GiB from the `vprofile-nfs-retain` StorageClass.

`mysql-pvc.yaml`:

``` yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: mysql-data
  namespace: vprofile
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: vprofile-nfs-retain
  resources:
    requests:
      storage: 20Gi
```

Apply and verify:

``` bash
kubectl apply -f mysql-pvc.yaml
kubectl get pvc -n vprofile
kubectl describe pvc mysql-data -n vprofile
kubectl get pv
```

Expected PVC state:

``` text
NAME         STATUS   CAPACITY   ACCESS MODES   STORAGECLASS
mysql-data   Bound    20Gi       RWO            vprofile-nfs-retain
```

### PVC parameter explanations

  -----------------------------------------------------------------------
  Parameter                           Meaning
  ----------------------------------- -----------------------------------
  `metadata.name`                     PVC name: `mysql-data`.

  `metadata.namespace`                Namespace containing the claim:
                                      `vprofile`.

  `accessModes: ReadWriteOnce`        Requests read-write mounting by a
                                      single node at a time. It does not
                                      itself provide MySQL replication or
                                      database HA.

  `storageClassName`                  Selects the NFS StorageClass used
                                      for dynamic provisioning.

  `resources.requests.storage`        Requests 20 GiB of storage.
  -----------------------------------------------------------------------

The StatefulSet mounts this claim at `/var/lib/mysql`, where MySQL
stores its database files.

------------------------------------------------------------------------

## 6. Create the MySQL Secret

The Secret stores the root and application password values separately
from the StatefulSet manifest.

`mysql-secret.yaml`:

``` yaml
apiVersion: v1
kind: Secret
metadata:
  name: mysql-secret
  namespace: vprofile
type: Opaque
stringData:
  mysql-root-password: "REPLACE_WITH_STRONG_ROOT_PASSWORD"
  mysql-app-password: "REPLACE_WITH_STRONG_APP_PASSWORD"
```

Apply and verify:

``` bash
kubectl apply -f mysql-secret.yaml
kubectl get secret mysql-secret -n vprofile
```

Do not print Secret values in terminal output, commit real credentials
to Git, or include them in this README.

**Application account status:** The `mysql-app-password` key was
prepared in the Secret, but the database application user and its grants
still need to be created and verified. The SQL dump creates application
tables; it does not create the dedicated MySQL application login.

For production, use an appropriate secret-management workflow, restrict
RBAC access to Secrets, and consider encryption at rest.

------------------------------------------------------------------------

## 7. Create the SQL initialization ConfigMap

The source SQL dump was approximately 5 KB and was available in the
current working directory as `db_backup.sql`.

The command that succeeded was:

``` bash
kubectl create configmap mysql-init-sql \
  --from-file=db_backup.sql=db_backup.sql \
  -n vprofile
```

### Command parameter explanations

  -----------------------------------------------------------------------
  Parameter                           Meaning
  ----------------------------------- -----------------------------------
  `kubectl`                           Kubernetes command-line client.

  `create`                            Creates a resource.

  `configmap`                         Specifies the resource type.

  `mysql-init-sql`                    Name of the ConfigMap.

  `--from-file`                       Loads a local file into the
                                      ConfigMap.

  `db_backup.sql=`                    Sets the ConfigMap data key to
                                      `db_backup.sql`.

  `db_backup.sql`                     Local source file path, relative to
                                      the current working directory.

  `-n vprofile`                       Creates the ConfigMap in the
                                      `vprofile` namespace.
  -----------------------------------------------------------------------

The file path is read from the machine where `kubectl` is executed, not
from a Kubernetes worker node. The earlier command failed because
`./database/init/db_backup.sql` did not exist relative to that shell's
current directory. Using `db_backup.sql=db_backup.sql` succeeded because
the file was in the current directory.

Verify the ConfigMap:

``` bash
kubectl get configmap mysql-init-sql -n vprofile
kubectl describe configmap mysql-init-sql -n vprofile
```

The ConfigMap key is `db_backup.sql`, and its value is the SQL file
content.

### What the SQL dump contains

The dump was generated by MySQL 5.7.18 and targets the `accounts`
database. It contains table definitions and sample records for:

-   `role`
-   `user`
-   `user_role`

It also includes primary keys, a foreign-key relationship from
`user_role` to the other tables, and MySQL session settings.

The SQL file was mounted into the container at:

``` text
/docker-entrypoint-initdb.d/db_backup.sql
```

The official MySQL image executes supported initialization files in this
directory when it initializes a new, empty data directory.

**Initialization scripts are not rerun on every Pod restart.** If
`/var/lib/mysql` already contains an initialized database, adding or
changing the ConfigMap will not automatically re-import the SQL file.

------------------------------------------------------------------------

## 8. Create the MySQL headless Service

`mysql-service.yaml`:

``` yaml
apiVersion: v1
kind: Service
metadata:
  name: db01
  namespace: vprofile
  labels:
    app: mysql
spec:
  clusterIP: None
  selector:
    app: mysql
  ports:
    - name: mysql
      port: 3306
      targetPort: 3306
      protocol: TCP
```

Apply:

``` bash
kubectl apply -f mysql-service.yaml
kubectl get service db01 -n vprofile
```

### Service parameter explanations

  -----------------------------------------------------------------------
  Parameter                           Meaning
  ----------------------------------- -----------------------------------
  `metadata.name`                     Service DNS name: `db01`.

  `clusterIP: None`                   Creates a headless Service;
                                      Kubernetes does not allocate a
                                      virtual ClusterIP.

  `selector`                          Selects Pods labelled `app: mysql`.

  `port`                              Service port exposed to clients.

  `targetPort`                        Container port receiving the
                                      traffic: 3306.

  `protocol: TCP`                     MySQL client connections use TCP.
  -----------------------------------------------------------------------

Because this is a headless Service associated with the StatefulSet, its
DNS records support discovery of the StatefulSet Pod. Other Pods in the
same namespace can use `db01:3306`.

------------------------------------------------------------------------

## 9. Create the MySQL StatefulSet

A StatefulSet is appropriate for a database because it provides stable
Pod identity and works with persistent storage. A single replica was
configured for this migration phase.

`mysql-statefulset.yaml`:

``` yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: mysql
  namespace: vprofile
spec:
  serviceName: db01
  replicas: 1

  selector:
    matchLabels:
      app: mysql

  template:
    metadata:
      labels:
        app: mysql

    spec:
      terminationGracePeriodSeconds: 60

      containers:
        - name: mysql
          image: mysql:8.0.33
          imagePullPolicy: IfNotPresent

          ports:
            - name: mysql
              containerPort: 3306
              protocol: TCP

          env:
            - name: MYSQL_ROOT_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: mysql-secret
                  key: mysql-root-password

            - name: MYSQL_DATABASE
              value: accounts

          volumeMounts:
            - name: mysql-storage
              mountPath: /var/lib/mysql

            - name: mysql-init
              mountPath: /docker-entrypoint-initdb.d/db_backup.sql
              subPath: db_backup.sql
              readOnly: true

          startupProbe:
            exec:
              command:
                - sh
                - -c
                - 'mysqladmin ping -h 127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" --silent'
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 30

          readinessProbe:
            exec:
              command:
                - sh
                - -c
                - 'mysqladmin ping -h 127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" --silent'
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 3

          livenessProbe:
            exec:
              command:
                - sh
                - -c
                - 'mysqladmin ping -h 127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" --silent'
            periodSeconds: 20
            timeoutSeconds: 5
            failureThreshold: 6

      volumes:
        - name: mysql-storage
          persistentVolumeClaim:
            claimName: mysql-data

        - name: mysql-init
          configMap:
            name: mysql-init-sql
```

Apply:

``` bash
kubectl apply -f mysql-statefulset.yaml
```

### Important StatefulSet parameters

  -----------------------------------------------------------------------
  Parameter                           Meaning
  ----------------------------------- -----------------------------------
  `serviceName`                       Governing headless Service for the
                                      StatefulSet: `db01`.

  `replicas: 1`                       Runs one MySQL Pod. More replicas
                                      do not automatically configure
                                      MySQL replication.

  `selector`                          Matches the Pod labels managed by
                                      the StatefulSet.

  `image`                             Runs MySQL 8.0.33.

  `MYSQL_ROOT_PASSWORD`               Reads the root password from the
                                      Secret.

  `MYSQL_DATABASE`                    Tells the official image to create
                                      the initial `accounts` database.

  `volumeMounts`                      Mounts persistent database files
                                      and the SQL initialization file.

  `claimName`                         Uses the existing `mysql-data` PVC.

  `subPath`                           Mounts only the `db_backup.sql` key
                                      as a file at the specified path.

  `startupProbe`                      Allows a longer startup period
                                      before Kubernetes evaluates the
                                      other probes.

  `readinessProbe`                    Checks whether MySQL is accepting
                                      local connections before marking
                                      the Pod ready.

  `livenessProbe`                     Checks whether the MySQL server
                                      responds; repeated failures cause
                                      the container to restart.

  `terminationGracePeriodSeconds`     Allows time for a graceful
                                      shutdown.
  -----------------------------------------------------------------------

The MySQL root password is passed through an environment variable
sourced from the Secret. The probe commands use that variable to
authenticate.

------------------------------------------------------------------------

## 10. Deployment checks and observed initialization

Watch the Pod:

``` bash
kubectl get pods -n vprofile -w
```

Inspect the resources:

``` bash
kubectl get statefulset,pods,svc,pvc -n vprofile
```

Inspect the logs:

``` bash
kubectl logs mysql-0 -n vprofile --tail=100
```

### Initialization evidence observed in the logs

The logs showed these messages:

``` text
[Entrypoint]: Creating database accounts
[Entrypoint]: running /docker-entrypoint-initdb.d/db_backup.sql
[Entrypoint]: MySQL init process done. Ready for start up.
[Server]: ready for connections.
Version: '8.0.33'
port: 3306
```

This confirms that the entrypoint created the `accounts` database, ran
the mounted SQL file, completed its initialization sequence, and started
the MySQL server listening on port 3306.

The logs also showed warnings about timezone files, the deprecated
`--skip-host-cache` option, a self-signed CA certificate, and PID-file
permissions. These warnings were not accompanied by an initialization
failure in the supplied log excerpt.

An earlier log line reported that `root@localhost` was created with an
empty password during the initial bootstrap. The MySQL image can use an
insecure initialization stage before configuring the final account. That
warning alone does not establish whether the final root password works.
Verify authentication with the command below.

------------------------------------------------------------------------

## 11. Final verification commands

### Check the root password and server availability

``` bash
kubectl exec mysql-0 -n vprofile -- sh -c \
'mysqladmin ping -h 127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD"'
```

Expected response:

``` text
mysqld is alive
```

### List databases

``` bash
kubectl exec mysql-0 -n vprofile -- sh -c \
'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SHOW DATABASES;"'
```

### List tables in the `accounts` database

``` bash
kubectl exec mysql-0 -n vprofile -- sh -c \
'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" accounts -e "SHOW TABLES;"'
```

Expected tables:

``` text
role
user
user_role
```

### Check Kubernetes resources

``` bash
kubectl get statefulset,pods,svc,pvc -n vprofile
```

Expected high-level state:

-   StatefulSet `mysql`: 1 desired and 1 ready replica.
-   Pod `mysql-0`: `1/1 Running`.
-   Service `db01`: present.
-   PVC `mysql-data`: `Bound`.

**Verification status:** The supplied logs confirm successful SQL-script
execution and MySQL startup. The actual output of the root
authentication test and `SHOW TABLES` command was not included in the
conversation. Run these checks before marking all database validation
complete.

------------------------------------------------------------------------

## 12. Important operational notes and remaining work

### A. Create a dedicated application database user

The Secret contains a `mysql-app-password` key, but a dedicated database
login and grants have not yet been created or verified.

Before deploying the VProfile application:

1.  Confirm the database username expected by the application
    configuration.
2.  Create that MySQL user.
3.  Grant only the required privileges on `accounts`.
4.  Configure the application to use that username and the Secret
    password.
5.  Test an application-style connection.

Do not use the root account for the application.

### B. Persistent storage and backups

-   The PVC keeps database files outside the Pod lifecycle.
-   A Pod restart does not mean the database is recreated.
-   A PVC/PV retention policy is not a database backup.
-   Establish and test MySQL backups and restores.
-   Verify NFS provisioner deletion behavior before relying on the
    custom StorageClass for production data retention.

### C. Single-replica limitation

This deployment uses one MySQL Pod. A StatefulSet and persistent volume
provide stable identity and storage, but they do not provide database
replication or automatic database failover.

### D. Security improvements for a production deployment

Before production use, review:

-   Kubernetes Secret access and encryption at rest.
-   MySQL application-user privileges.
-   NetworkPolicies limiting database access to required application
    Pods.
-   Container security context and resource requests/limits.
-   Backup, restore, and disaster-recovery procedures.
-   MySQL version support and upgrade planning.

------------------------------------------------------------------------

## 13. Database phase resource inventory

  -----------------------------------------------------------------------
  Resource                Name                    Purpose
  ----------------------- ----------------------- -----------------------
  Namespace               `vprofile`              Isolates VProfile
                                                  resources.

  StorageClass            `vprofile-nfs-retain`   Dynamically provisions
                                                  NFS storage with PV
                                                  reclaim policy
                                                  `Retain`.

  PVC                     `mysql-data`            Requests 20 GiB for
                                                  MySQL database files.

  Secret                  `mysql-secret`          Holds root and
                                                  application password
                                                  values.

  ConfigMap               `mysql-init-sql`        Holds `db_backup.sql`.

  StatefulSet             `mysql`                 Runs one MySQL 8.0.33
                                                  Pod.

  Service                 `db01`                  Headless Service for
                                                  MySQL discovery on port
                                                  3306.
  -----------------------------------------------------------------------

## 14. Database phase completion checklist

-   [x] Create the `vprofile` namespace.
-   [x] Create the `vprofile-nfs-retain` StorageClass.
-   [x] Create the `mysql-data` PVC.
-   [x] Create the `mysql-secret` Secret.
-   [x] Create the `mysql-init-sql` ConfigMap from `db_backup.sql`.
-   [x] Create the `db01` headless Service.
-   [x] Deploy the MySQL StatefulSet.
-   [x] Observe MySQL executing the initialization SQL.
-   [x] Observe MySQL reporting that it is ready for connections.
-   [ ] Verify root authentication using the Secret.
-   [ ] Verify the `accounts` database and its three tables.
-   [ ] Create and test the dedicated VProfile application database
    user.
-   [ ] Establish and test a database backup and restore procedure.

**Next phase:** Memcached Deployment and Service. Before connecting the
VProfile application, complete the database authentication, schema, and
application-user checks above.
