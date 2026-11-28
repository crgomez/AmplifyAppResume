# Spacelift integration roles (Requirement 15 criteria 6 through 11).
# Spacelift's AWS principal and the External IDs are AWS_Stack environment
# variables, never literals (O-13). Role names, policy names, the bucket list,
# and every action list come from spacelift-iam.json, which the Operator
# renderer render-iam.py also reads.

variable "spacelift_aws_account_id" {
  description = "Spacelift's AWS principal account, as shown on the Spacelift integration screen. It differs between spacelift.io and us.spacelift.io tenants. Set as non-secret AWS_Stack env var TF_VAR_spacelift_aws_account_id."
  type        = string
  # No default (O-13).
  validation {
    condition     = can(regex("^[0-9]{12}$", var.spacelift_aws_account_id))
    error_message = "spacelift_aws_account_id must be exactly 12 digits."
  }
}

variable "spacelift_plan_external_id" {
  description = "Set as AWS_Stack env var TF_VAR_spacelift_plan_external_id (secret). Not committed."
  type        = string
  sensitive   = true
}

variable "spacelift_apply_external_id" {
  description = "Set as AWS_Stack env var TF_VAR_spacelift_apply_external_id (secret). Not committed."
  type        = string
  sensitive   = true
}

locals {
  spacelift_iam = jsondecode(file("${path.module}/spacelift-iam.json")) # shared with render-iam.py

  managed_bucket_arns     = [for b in local.spacelift_iam.managed_buckets : "arn:aws:s3:::${b}"]
  s3_bucket_read_actions  = local.spacelift_iam.s3_bucket_read_actions # provider refresh calls
  s3_bucket_write_actions = local.spacelift_iam.s3_bucket_write_actions

  integration_role_arns = [
    for r in [local.spacelift_iam.plan_role, local.spacelift_iam.apply_role] :
    "arn:aws:iam::${var.aws_account_id}:role/${r}"
  ]
}

data "aws_iam_policy_document" "spacelift_plan_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.spacelift_aws_account_id}:root"]
    }
    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.spacelift_plan_external_id] # <account>@<plan-integration>@<aws-stack>@read
    }
  }
}

data "aws_iam_policy_document" "spacelift_apply_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.spacelift_aws_account_id}:root"]
    }
    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.spacelift_apply_external_id] # <account>@<apply-integration>@<aws-stack>@write
    }
  }
}

resource "aws_iam_role" "spacelift_plan" {
  name                 = local.spacelift_iam.plan_role
  assume_role_policy   = sensitive(data.aws_iam_policy_document.spacelift_plan_trust.json)
  max_session_duration = 3600
}

resource "aws_iam_role" "spacelift_apply" {
  name                 = local.spacelift_iam.apply_role
  assume_role_policy   = sensitive(data.aws_iam_policy_document.spacelift_apply_trust.json)
  max_session_duration = 3600
}

data "aws_iam_policy_document" "spacelift_plan" {
  statement {
    sid       = "S3BucketRead" # Requirement 15 criterion 8: Read and List levels only
    actions   = local.s3_bucket_read_actions
    resources = local.managed_bucket_arns
  }
  statement {
    sid       = "IntegrationRoleRead"
    actions   = local.spacelift_iam.iam_read_actions
    resources = local.integration_role_arns
  }
}

data "aws_iam_policy_document" "spacelift_apply" {
  statement {
    sid       = "S3BucketConfiguration" # Requirement 15 criterion 9: bucket ARNs only, no object ARN, no iam:*
    actions   = concat(local.s3_bucket_read_actions, local.s3_bucket_write_actions)
    resources = local.managed_bucket_arns
  }
}

resource "aws_iam_role_policy" "spacelift_plan" {
  name   = local.spacelift_iam.plan_policy_name
  role   = aws_iam_role.spacelift_plan.id
  policy = data.aws_iam_policy_document.spacelift_plan.json
}

resource "aws_iam_role_policy" "spacelift_apply" {
  name   = local.spacelift_iam.apply_policy_name
  role   = aws_iam_role.spacelift_apply.id
  policy = data.aws_iam_policy_document.spacelift_apply.json
}
