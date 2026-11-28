# CU-A2 (Requirement 16 criterion 5, Requirement 13 criterion 4).
# IDs are literal strings because Terraform 1.5 accepts nothing else here.
# Left in place after the import; they are idempotent once the resources are in state.

import {
  to = aws_s3_bucket_public_access_block.legacy
  id = "crgomez.com"
}

import {
  to = aws_s3_bucket_acl.legacy
  id = "crgomez.com,private"
}

import {
  to = aws_iam_role.spacelift_plan
  id = "spacelift-crgomez-plan"
}

import {
  to = aws_iam_role.spacelift_apply
  id = "spacelift-crgomez-apply"
}

import {
  to = aws_iam_role_policy.spacelift_plan
  id = "spacelift-crgomez-plan:terraform-aws-plan"
}

import {
  to = aws_iam_role_policy.spacelift_apply
  id = "spacelift-crgomez-apply:terraform-aws-apply"
}
