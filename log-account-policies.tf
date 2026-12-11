##
# (c) 2021-2026
#     Cloud Ops Works LLC - https://cloudops.works/
#     Find us on:
#       GitHub: https://github.com/cloudopsworks
#       WebSite: https://cloudops.works
#     Distributed Under Apache v2.0 License
#

# Typed blocks render the PutAccountPolicy document for their policy type;
# policy_document passes raw JSON through (TRANSFORMER_POLICY has no typed
# block because its processor list has no fixed shape). Optional document keys
# are added only when set, because a null key would differ from what AWS
# returns. Validations in variables-cw.tf repeat the typed-block-to-type rule.
locals {
  log_account_policies = var.cloudwatch.log_account_policies

  log_account_policy_types = {
    for name, policy in local.log_account_policies : name => coalesce(
      policy.policy_type,
      policy.data_protection != null ? "DATA_PROTECTION_POLICY" :
      policy.subscription_filter != null ? "SUBSCRIPTION_FILTER_POLICY" :
      policy.field_index != null ? "FIELD_INDEX_POLICY" :
      "METRIC_EXTRACTION_POLICY"
    )
  }

  # Managed identifiers may be given by name; custom identifier names and ARNs
  # are used as they are. AWS requires the same list in both statements.
  log_data_protection_identifiers = {
    for name, policy in local.log_account_policies : name => [
      for id in policy.data_protection.data_identifiers :
      startswith(id, "arn:") || contains(keys(policy.data_protection.custom_data_identifiers), id) ? id :
      "arn:${data.aws_partition.current.partition}:dataprotection::aws:data-identifier/${id}"
    ] if policy.data_protection != null
  }

  log_data_protection_documents = {
    for name, policy in local.log_account_policies : name => jsonencode(merge(
      {
        Name    = coalesce(policy.data_protection.name, name)
        Version = "2021-06-01"
        Statement = [
          {
            Sid            = "audit-policy"
            DataIdentifier = local.log_data_protection_identifiers[name]
            Operation = {
              Audit = {
                FindingsDestination = merge(
                  policy.data_protection.findings_destination.log_group == null ? {} : {
                    CloudWatchLogs = { LogGroup = policy.data_protection.findings_destination.log_group }
                  },
                  policy.data_protection.findings_destination.delivery_stream == null ? {} : {
                    Firehose = { DeliveryStream = policy.data_protection.findings_destination.delivery_stream }
                  },
                  policy.data_protection.findings_destination.s3_bucket == null ? {} : {
                    S3 = { Bucket = policy.data_protection.findings_destination.s3_bucket }
                  }
                )
              }
            }
          },
          {
            Sid            = "redact-policy"
            DataIdentifier = local.log_data_protection_identifiers[name]
            Operation = {
              Deidentify = {
                MaskConfig = {}
              }
            }
          }
        ]
      },
      policy.data_protection.description == null ? {} : {
        Description = policy.data_protection.description
      },
      length(policy.data_protection.custom_data_identifiers) == 0 ? {} : {
        Configuration = {
          CustomDataIdentifier = [
            for id_name, regex in policy.data_protection.custom_data_identifiers : { Name = id_name, Regex = regex }
          ]
        }
      }
    )) if policy.data_protection != null
  }

  log_subscription_filter_documents = {
    for name, policy in local.log_account_policies : name => jsonencode(merge(
      {
        DestinationArn = policy.subscription_filter.destination_arn
        FilterPattern  = policy.subscription_filter.filter_pattern
      },
      policy.subscription_filter.role_arn == null ? {} : { RoleArn = policy.subscription_filter.role_arn },
      policy.subscription_filter.distribution == null ? {} : { Distribution = policy.subscription_filter.distribution }
    )) if policy.subscription_filter != null
  }

  log_field_index_documents = {
    for name, policy in local.log_account_policies : name => jsonencode(merge(
      length(policy.field_index.fields) == 0 ? {} : { Fields = policy.field_index.fields },
      length(policy.field_index.facets) == 0 ? {} : {
        FieldsV2 = { for field in policy.field_index.facets : field => { type = "FACET" } }
      }
    )) if policy.field_index != null
  }

  log_metric_extraction_documents = {
    for name, policy in local.log_account_policies : name => jsonencode({
      EmbeddedMetricFormat = { Status = policy.metric_extraction.emf_status }
    }) if policy.metric_extraction != null
  }

  log_account_policy_documents = merge(
    { for name, policy in local.log_account_policies : name => policy.policy_document if policy.policy_document != null },
    local.log_data_protection_documents,
    local.log_subscription_filter_documents,
    local.log_field_index_documents,
    local.log_metric_extraction_documents
  )

  # excluded_log_groups uses the subscription-filter selector form from the AWS
  # documentation; otherwise the raw selection_criteria is passed through, with
  # "" treated as unset as the provider does.
  log_account_policy_selection_criteria = {
    for name, policy in local.log_account_policies : name => (
      policy.subscription_filter == null ? (policy.selection_criteria == "" ? null : policy.selection_criteria) :
      length(policy.subscription_filter.excluded_log_groups) == 0 ? (policy.selection_criteria == "" ? null : policy.selection_criteria) :
      format("LogGroupName NOT IN [%s]", join(", ", [for group in policy.subscription_filter.excluded_log_groups : jsonencode(group)]))
    )
  }
}

resource "aws_cloudwatch_log_account_policy" "this" {
  for_each = local.log_account_policies

  policy_name        = each.key
  policy_type        = local.log_account_policy_types[each.key]
  policy_document    = local.log_account_policy_documents[each.key]
  scope              = each.value.scope
  selection_criteria = local.log_account_policy_selection_criteria[each.key]
}
