## Separate fluent-bit release for the AWS VPC CNI plugin host log.
## Runs alongside the main fluent-bit release so that changes here never restart,
## reconfigure or share buffers with the existing log pipelines.
## It is deliberately low-priority and tightly capped so it can't compete with them for node or OpenSearch resources.
image:
  repository: fluent/fluent-bit
  tag: 4.2.0
  pullPolicy: Always

serviceMonitor:
  enabled: true
  interval: 10s
  scrapeTimeout: 10s

# Reuse the existing IRSA service account so it can write to OpenSearch
serviceAccount:
  create: false
  name: fluent-bit-cp-managed

rbac:
  create: false

tolerations:
  - key: node-role.kubernetes.io/master
    effect: NoSchedule
  - key: "monitoring-node"
    operator: "Equal"
    value: "true"
    effect: "NoSchedule"
  - key: "ingress-node"
    operator: "Equal"
    value: "true"
    effect: "NoSchedule"

securityContext:
  capabilities:
    drop:
      - NET_RAW

resources:
  requests:
    cpu: 50m
    memory: 100Mi
  limits:
    cpu: 500m
    memory: 512Mi

# Used to tag records with the node they came from
env:
  - name: NODE_NAME
    valueFrom:
      fieldRef:
        fieldPath: spec.nodeName

## https://docs.fluentbit.io/manual/administration/configuring-fluent-bit/configuration-file
config:
  # Storage and tail DBs are kept on the host (/var/log is a hostPath) so offsets survive pod restarts,
  # and in their own directory so they never collide with the main fluent-bit release.
  service: |
    [SERVICE]
        Flush                             1
        Log_Level                         info
        Daemon                            Off
        Grace                             30
        Parsers_File                      parsers.conf
        Parsers_File                      custom_parsers.conf
        HTTP_Server                       On
        HTTP_Listen                       0.0.0.0
        HTTP_Port                         2020
        Storage.path                      /var/log/flb-storage-aws-routed-eni/
        Storage.max_chunks_up             16
        Storage.backlog.mem_limit         32MB

  # plugin.log records each pod network add/delete with K8S_POD_NAMESPACE, K8S_POD_NAME and the IP assigned.
  # It's low volume (one entry per pod add/delete). ipamd.log is left to the main release's ipamd input to avoid
  # doubling its (DEBUG-level) indexing load on OpenSearch.
  inputs: |
    [INPUT]
        Name                              tail
        Alias                             aws_routed_eni
        Tag                               aws-routed-eni.*
        Path                              /var/log/aws-routed-eni/plugin.log
        Path_Key                          log_file
        Parser                            aws-cni-json
        Refresh_Interval                  5
        Buffer_Max_Size                   5MB
        Buffer_Chunk_Size                 1M
        DB                                /var/log/flb-storage-aws-routed-eni/aws-routed-eni.db
        DB.locking                        true
        Storage.type                      filesystem
        Storage.pause_on_chunks_overlimit True

  filters: |
    [FILTER]
        Name                              record_modifier
        Alias                             aws_routed_eni_node_name
        Match                             aws-routed-eni.*
        Record                            node_name $${NODE_NAME}

  # Buffering is capped so a failing output can't fill the node disk shared with the main pipeline
  outputs: |
    [OUTPUT]
        Name                              opensearch
        Alias                             aws_routed_eni_os
        Match                             aws-routed-eni.*
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_aws_routed_eni
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False
        Storage.total_limit_size          256M

  ## https://docs.fluentbit.io/manual/pipeline/parsers
  # AWS VPC CNI host log files are JSON lines
  customParsers: |
    [PARSER]
        Name         aws-cni-json
        Format       json
        Time_Key     ts
        Time_Format  %Y-%m-%dT%H:%M:%S.%L%z
        Time_Keep    On

# No priorityClassName: unlike the main release (system-cluster-critical), this must never preempt
# workloads to get scheduled, and is evicted ahead of them under node pressure.
