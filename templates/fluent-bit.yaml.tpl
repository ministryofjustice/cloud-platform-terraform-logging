image:
  repository: fluent/fluent-bit
  # Override until the next Helm chart bump includes this Fluent Bit version.
  tag: 4.2.0
  pullPolicy: Always

serviceMonitor:
  enabled: true
  interval: 10s
  scrapeTimeout: 10s

serviceAccount:
  create: false
  name: fluent-bit-cp-managed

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

luaScripts:
  cb_extract_team_values.lua: |
    function cb_extract_team_values(tag, timestamp, record)
      local new_record = record

      if record["kubernetes"]["annotations"] == nil then
        new_record["kubernetes"]["annotations"] = {}
        new_record["kubernetes"]["annotations"]["github_teams"] = "all-org-members"
        new_record["github_teams"] = "all-org-members"

        return 1, timestamp, new_record
      end

      if record["kubernetes"]["annotations"]["github_teams"] == nil or record["kubernetes"]["annotations"]["github_teams"] == '' then
        new_record["kubernetes"]["annotations"]["github_teams"] = "all-org-members"
        new_record["github_teams"] = "all-org-members"

        return 1, timestamp, new_record
      end

      local github_team = string.gmatch(record["kubernetes"]["annotations"]["github_teams"], "[^_]+")

      local team_matches = {}

      for team in github_team do
        table.insert(team_matches, team)
      end

      if #team_matches > 0 then
        new_record["github_teams"] = team_matches
        return 1, timestamp, new_record
      else
        return 0, timestamp, record
      end
    end

  # Remove this filter after upgrading external-dns to v0.19.0 or later.
  # https://github.com/kubernetes-sigs/external-dns/issues/5581
  cb_filter_external_dns_warnings.lua: |
    function cb_filter_external_dns_warnings(tag, timestamp, record)
      if record["kubernetes"] == nil then
        return 1, timestamp, record
      end

      if record["kubernetes"]["container_name"] ~= "external-dns" then
        return 1, timestamp, record
      end

      local log = record["log"]
      if log == nil then
        return 1, timestamp, record
      end

      if string.find(log, "disallowed rune", 1, true) then
        return -1, timestamp, record
      end

      return 1, timestamp, record
    end

  cb_extract_envoy_team_values.lua: |
    -- Best-effort join: only alerts processed before the access record can be attached.
    -- Never emit standalone alerts: they lack application team access controls.
    local request_cache = {}
    local cached_requests = 0
    local cached_bytes = 0
    local next_cleanup = 0
    local cache_ttl = 60
    local max_requests = 1024
    local max_bytes = 4 * 1024 * 1024
    local max_messages = 64

    local function remove_cached_request(key)
      cached_bytes = cached_bytes - request_cache[key].bytes
      cached_requests = cached_requests - 1
      request_cache[key] = nil
    end

    function cb_extract_envoy_team_values(tag, timestamp, record)
      local now = os.time()
      if now >= next_cleanup then
        local expired = 0
        for key, entry in pairs(request_cache) do
          if now - entry.created_at >= cache_ttl then
            remove_cached_request(key)
            expired = expired + 1
          end
        end
        if expired > 0 then
          print("[warn] Coraza join: expired " .. expired .. " unmatched requests; WAF details were not attached")
        end
        next_cleanup = now + 1
      end

      -- 1. Check if this is a Coraza JSON line (has "caller" containing "coraza" or "msg" with [id "...)
      local is_coraza = (type(record["caller"]) == "string" and string.find(record["caller"], "coraza", 1, true) ~= nil)
                     or (type(record["msg"]) == "string" and string.find(record["msg"], '[id "', 1, true) ~= nil)

      if is_coraza then
        -- Cache messages for access logs; do not index unscoped Coraza records.
        if type(record["msg"]) == "string" then
          local request_id = string.match(record["msg"], '%[unique_id%s+"([^"]+)"%]')
          if request_id then
            -- The input tag scopes IDs to the proxy container log.
            local key = tag .. "\0" .. request_id
            local entry = request_cache[key]
            local message_bytes = #record["msg"]
            if cached_bytes + message_bytes > max_bytes
               or (entry == nil and cached_requests >= max_requests)
               or (entry ~= nil and #entry.messages >= max_messages) then
              print("[warn] Coraza join: cache limit reached; WAF details were not attached")
            else
              if entry == nil then
                entry = {created_at = now, messages = {}, bytes = 0}
                request_cache[key] = entry
                cached_requests = cached_requests + 1
              end
              table.insert(entry.messages, record["msg"])
              entry.bytes = entry.bytes + message_bytes
              cached_bytes = cached_bytes + message_bytes
            end
          else
            print("[warn] Coraza join: alert missing unique_id; WAF details were not attached")
          end
        end
        return -1, timestamp, record
      elseif record["method"] == nil and record["response_code"] == nil then
        -- Drop other unparsed plain-text noise (e.g. Envoy C++ startup banners)
        return -1, timestamp, record
      else
        local request_id = record["x-request-id"]
        if type(request_id) == "string" and request_id ~= "" then
          local key = tag .. "\0" .. request_id
          local entry = request_cache[key]
          if entry then
            record["coraza_raw_message"] = entry.messages
            remove_cached_request(key)
          end
        end
      end

      -- 2. Clean up null/empty waf metadata on normal access logs
      if type(record["waf"]) ~= "table" then
        record["waf"] = nil
      end

      -- 3. Populate github_teams array (or fallback) for OpenSearch team filtering
      local raw_team = record["github_team"]
      if type(raw_team) ~= "string" or raw_team == "" then
        record["github_teams"] = "all-org-members"
        return 1, timestamp, record
      end

      local teams = {}
      for t in string.gmatch(raw_team, "[^_]+") do
        table.insert(teams, t)
      end

      record["github_teams"] = (#teams > 0) and teams or "all-org-members"
      return 1, timestamp, record
    end


# https://docs.fluentbit.io/manual/administration/configuring-fluent-bit/configuration-file
config:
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
        Storage.path                      /var/log/flb-storage/
        # Limit in-memory chunks and memory used to process undelivered backlog.
        Storage.max_chunks_up             256
        Storage.backlog.mem_limit         2GB

  inputs: |
    [INPUT]
        Name                              tail
        Alias                             user_app_data
        Tag                               kubernetes.*
        Path                              /var/log/containers/*.log
        Exclude_Path                      *nginx-ingress*.log,eventrouter-*.log,*envoy*.log
        Parser                            cri-containerd
        Multiline.parser                  docker, cri
        Refresh_Interval                  5
        Skip_Long_Lines                   On
        # Stop monitoring a file if a line exceeds this per-file buffer limit.
        Buffer_Max_Size                   2MB
        Buffer_Chunk_Size                 2MB
        Offset_Key                        pause_position_kubernetes
        DB                                kubernetes.db
        DB.locking                        true
        # https://docs.fluentbit.io/manual/administration/buffering-and-storage#filesystem-buffering-to-the-rescue
        Storage.type                      filesystem
        # https://docs.fluentbit.io/manual/administration/backpressure#storage.max_chunks_up
        Storage.pause_on_chunks_overlimit Off
        Threaded                          True

    [INPUT]
        Name                              tail
        Alias                             default_nginx_ingress
        Tag                               nginx-ingress.*
        Path                              /var/log/containers/nginx-ingress-default*controller*_ingress-controllers_*.log
        Exclude_Path                      /var/log/containers/*nginx-ingress-modsec*controller*_ingress-controllers_*.log
        Parser                            cri-containerd
        Refresh_Interval                  1
        Skip_Long_Lines                   On
        Buffer_Max_Size                   20MB
        Buffer_Chunk_Size                 256KB
        Rotate_Wait                       10
        Offset_Key                        pause_position_nginx_ingress
        DB                                nginx-ingress.db
        DB.locking                        true
        Storage.type                      filesystem
        Storage.pause_on_chunks_overlimit Off
        Threaded                          True

    [INPUT]
        Name                              tail
        Alias                             internal_nginx_ingress
        Tag                               nginx-ingress.*
        Path                              /var/log/containers/nginx-ingress-internal*controller*_ingress-controllers_*.log
        Exclude_Path                      /var/log/containers/*nginx-ingress-modsec*controller*_ingress-controllers_*.log
        Parser                            cri-containerd
        Refresh_Interval                  1
        Skip_Long_Lines                   On
        Buffer_Max_Size                   20MB
        Buffer_Chunk_Size                 256KB
        Rotate_Wait                       10
        Offset_Key                        pause_position_nginx_ingress
        DB                                nginx-ingress.db
        DB.locking                        true
        Storage.type                      filesystem
        Storage.pause_on_chunks_overlimit Off
        Threaded                          True

    [INPUT]
        Name                              kubernetes_events
        Alias                             eventrouter
        Tag                               eventrouter.*
        DB                                eventrouter.db
        # Poll interval in seconds and maximum events per API request.
        interval_sec                      60
        kube_request_limit                250
        Storage.type                      filesystem
        Storage.pause_on_chunks_overlimit True

    [INPUT]
        Name                              tail
        Alias                             kube_apiserver_audit
        Tag                               kube-apiserver-audit.*
        Path                              /var/log/kube-apiserver-audit.log
        Parser                            cri-containerd
        Refresh_Interval                  5
        Buffer_Max_Size                   5MB
        Buffer_Chunk_Size                 1M
        Offset_Key                        pause_position_api
        DB                                kube-apiserver-audit.db
        DB.locking                        true
        Storage.type                      filesystem
        Storage.pause_on_chunks_overlimit True

    [INPUT]
        Name                              tail
        Alias                             ipamd
        Tag                               ipamd.*
        Path                              /var/log/aws-routed-eni/ipamd.log
        Parser                            cri-containerd
        Refresh_Interval                  5
        Buffer_Max_Size                   5MB
        Buffer_Chunk_Size                 1M
        Offset_Key                        pause_position_ipamd
        DB                                ipamd.db
        DB.locking                        true
        Storage.type                      filesystem
        Storage.pause_on_chunks_overlimit True

    # Collect both Envoy access logs and Coraza WAF alerts.
    # Envoy Gateway logs for live, non-live, internal-live and internal-non-live environments
    [INPUT]
        Name                              tail
        Tag                               kube.default_prod_envoy_gateway
        Path                              /var/log/containers/default-envoy-proxy*_envoy-gateway-system_*.log,/var/log/containers/default-*-envoy-proxy*_envoy-gateway-system_*.log
        Exclude_Path                      *.gz,*.tmp,*default-non-prod-*.log
        Parser                            cri-containerd
        DB                                /var/log/flb_eg_envoy.db
        Refresh_Interval                  10
        Mem_Buf_Limit                     50MB
        Skip_Long_Lines                   On

    [INPUT]
        Name                              tail
        Tag                               kube.default_non_prod_envoy_gateway
        Path                              /var/log/containers/default-non-prod-envoy-proxy*_envoy-gateway-system_*.log,/var/log/containers/default-non-prod-*-envoy-proxy*_envoy-gateway-system_*.log
        Exclude_Path                      *.gz,*.tmp
        Parser                            cri-containerd
        DB                                /var/log/flb_eg_envoy.db
        Refresh_Interval                  10
        Mem_Buf_Limit                     50MB
        Skip_Long_Lines                   On

    [INPUT]
        Name                              tail
        Tag                               kube.internal_prod_envoy_gateway
        Path                              /var/log/containers/internal-envoy-proxy*_envoy-gateway-system_*.log
        Exclude_Path                      *.gz,*.tmp
        Parser                            cri-containerd
        DB                                /var/log/flb_eg_envoy.db
        Refresh_Interval                  10
        Mem_Buf_Limit                     50MB
        Skip_Long_Lines                   On

    [INPUT]
        Name                              tail
        Tag                               kube.internal_non_prod_envoy_gateway
        Path                              /var/log/containers/internal-non-prod-envoy-proxy*_envoy-gateway-system_*.log
        Exclude_Path                      *.gz,*.tmp
        Parser                            cri-containerd
        DB                                /var/log/flb_eg_envoy.db
        Refresh_Interval                  10
        Mem_Buf_Limit                     50MB
        Skip_Long_Lines                   On

  filters: |
    [FILTER]
        Name                              kubernetes
        Alias                             user_app_data
        Match                             kubernetes.*
        Kube_Tag_Prefix                   kubernetes.var.log.containers.
        Kube_URL                          https://kubernetes.default.svc:443
        Kube_CA_File                      /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
        Kube_Token_File                   /var/run/secrets/kubernetes.io/serviceaccount/token
        K8S-Logging.Parser                On
        K8S-Logging.Exclude               On
        Merge_Log                         Off
        Buffer_Size                       1MB

    [FILTER]
        Name                              lua
        Alias                             user_app_data_os
        Match                             kubernetes.*
        script                            /fluent-bit/scripts/cb_extract_team_values.lua
        call                              cb_extract_team_values

    [FILTER]
        Name                              lua
        Alias                             external_dns_warnings_filter
        Match                             kubernetes.*
        script                            /fluent-bit/scripts/cb_filter_external_dns_warnings.lua
        call                              cb_filter_external_dns_warnings

    [FILTER]
        Name                              kubernetes
        Alias                             default_nginx_ingress
        Match                             nginx-ingress.*
        Kube_Tag_Prefix                   nginx-ingress.var.log.containers.
        Kube_URL                          https://kubernetes.default.svc:443
        Kube_CA_File                      /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
        Kube_Token_File                   /var/run/secrets/kubernetes.io/serviceaccount/token
        K8S-Logging.Parser                On
        K8S-Logging.Exclude               On
        Keep_Log                          Off
        Merge_Log                         On
        Merge_Log_Key                     log_processed
        Buffer_Size                       1MB

    # Enrich Envoy logs with Kubernetes pod metadata
    [FILTER]
        Name                              kubernetes
        Match                             kube.*
        Merge_Log                         Off
        Keep_Log                          On
        K8S-Logging.Parser                Off

    # Parse both Envoy JSON access logs and Coraza JSON logs
    [FILTER]
        Name                              parser
        Match                             kube.*
        Key_Name                          log
        Parser                            envoy-json
        Reserve_Data                      On

    # Attach github_teams and Coraza message fields and drop non-JSON noise
    [FILTER]
        Name                              lua
        Alias                             envoy_gateway_team_values
        Match                             kube.*
        script                            /fluent-bit/scripts/cb_extract_envoy_team_values.lua
        call                              cb_extract_envoy_team_values


  outputs: |
    [OUTPUT]
        Name                              opensearch
        Alias                             user_app_data_os
        Match                             kubernetes.*
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_kubernetes_cluster
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              opensearch
        Alias                             default_nginx_ingress_os
        Match                             nginx-ingress.*
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_kubernetes_ingress
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       10
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              opensearch
        Alias                             eventrouter_os
        Match                             eventrouter.*
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_eventrouter
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              opensearch
        Alias                             ipamd_os
        Match                             ipamd.*
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_ipamd
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              s3
        Alias                             user_app_data_s3
        Match                             kubernetes.*
        bucket                            ${s3_bucket_application_logs}
        region                            eu-west-2
        total_file_size                   5M
        upload_timeout                    10m
        store_dir                         /tmp/fluent-bit/s3
        store_dir_limit_size              1G
        s3_key_format                     /logs/%Y/%m/%d/%H/%M/%S-$UUID
        use_put_object                    true
        Retry_Limit                       False

    # Envoy access logs retain kube.* tags for shared parsing and route separately.
    # Envoy default prod and non-prod gateway logs retain kube.* tags for shared parsing and route separately.
    # Envoy internal prod and non-prod gateway logs retain kube.* tags for shared parsing and route separately.
    [OUTPUT]
        Name                              opensearch
        Alias                             default_prod_envoy_gateway_es
        Match                             kube.default_prod_envoy_gateway
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_default_envoy_gateway
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              opensearch
        Alias                             default_non_prod_envoy_gateway_es
        Match                             kube.default_non_prod_envoy_gateway
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_default_non_prod_envoy_gateway
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              opensearch
        Alias                             internal_prod_envoy_gateway_es
        Match                             kube.internal_prod_envoy_gateway
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_internal_envoy_gateway
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

    [OUTPUT]
        Name                              opensearch
        Alias                             internal_non_prod_envoy_gateway_es
        Match                             kube.internal_non_prod_envoy_gateway
        Host                              ${opensearch_app_host}
        Port                              443
        Type                              _doc
        Time_Key                          @timestamp
        Current_Time_Index                On
        Logstash_Prefix                   ${cluster}_internal_non_prod_envoy_gateway
        tls                               On
        Logstash_Format                   On
        Replace_Dots                      On
        Generate_ID                       On
        Retry_Limit                       False
        AWS_AUTH                          On
        AWS_REGION                        eu-west-2
        Suppress_Type_Name                On
        Buffer_Size                       False

  # https://docs.fluentbit.io/manual/pipeline/parsers
  customParsers: |
    [PARSER]
        Name                              generic-json
        Format                            json
        Time_Key                          time
        Time_Format                       %Y-%m-%dT%H:%M:%S.%L%z
        Time_Keep                         On

    # Populate the log field used by the routing and parser filters.
    [PARSER]
        # https://rubular.com/r/DjPmoX5HnQMesk
        Name                              cri-containerd
        Format                            regex
        Regex                             ^(?<time>[^ ]+) (?<stream>stdout|stderr) (?<logtag>[^ ]*) (?<log>.*)$
        Time_Key                          time
        Time_Format                       %Y-%m-%dT%H:%M:%S.%L%z

    [PARSER]
        Name                              envoy-json
        Format                            json
        Time_Key                          start_time
        Time_Format                       %Y-%m-%dT%H:%M:%S.%LZ

priorityClassName: system-cluster-critical
