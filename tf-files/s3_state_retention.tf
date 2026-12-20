# CU-A6: Legacy_State_Bucket retention (Requirement 15 criterion 19, task 19.1).
# Owner decision 2026-12-16: task 19.1 runs as S3 Lifecycle rules applied through the normal
# Change_Unit process (PR, AWS_Stack Proposed_Run, owner-confirmed Tracked_Run) instead of a
# manual delete. The bucket stays (R15.19); only crgomez/terraform.tfstate and its versions go.
# Rollback: none in S3. records/aws.tfstate (serial 4, the current version) stays the snapshot.
#
# Deviation from task 19.1 (owner accepted 2026-12-16; proposed DV-17): NoncurrentVersionExpiration
# has no Date element, so the four older noncurrent versions (noncurrent since 2022) qualify as soon
# as the rule takes effect, not on 2026-12-29. The current version (the snapshotted serial 4)
# is kept until the date. There is no deviation if this configuration is applied on or after
# 2026-12-28T19:45:00Z (records/state-migration-verified.txt + 30 days).
#
# The bucket and its existing PAB, versioning, and encryption settings are imported with zero
# changes (Requirement 13 criterion 4). Declaring the bucket without them makes trivy report
# AWS-0086/0087/0091/0093/0094 (Requirement 13 criterion 6 required-zero list) and AWS-0090.
# Import IDs are literal strings because Terraform 1.5 accepts nothing else here; the bucket name
# must also be in managed_buckets in spacelift-iam.json (Plan_Role and Apply_Role resources).
import {
  to = aws_s3_bucket.legacy_state
  id = "crgomez.com-state"
}
import {
  to = aws_s3_bucket_public_access_block.legacy_state
  id = "crgomez.com-state"
}
import {
  to = aws_s3_bucket_versioning.legacy_state
  id = "crgomez.com-state"
}
import {
  to = aws_s3_bucket_server_side_encryption_configuration.legacy_state
  id = "crgomez.com-state"
}
resource "aws_s3_bucket" "legacy_state" {
  bucket = "crgomez.com-state" # Legacy_State_Bucket
  lifecycle {
    prevent_destroy = true # R15.19: the bucket itself stays
  }
}
# Values as read back on 2026-12-20 (R15.18 hardening, task 7.2).
resource "aws_s3_bucket_public_access_block" "legacy_state" {
  bucket                  = aws_s3_bucket.legacy_state.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_versioning" "legacy_state" {
  bucket = aws_s3_bucket.legacy_state.id
  versioning_configuration {
    status = "Enabled"
  }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "legacy_state" {
  bucket = aws_s3_bucket.legacy_state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
# S3 accepts one lifecycle configuration per bucket; this resource owns all of it.
# The bucket had no lifecycle configuration before CU-A6 (NoSuchLifecycleConfiguration, 2026-12-20).
resource "aws_s3_bucket_lifecycle_configuration" "legacy_state" {
  bucket     = aws_s3_bucket.legacy_state.id
  depends_on = [aws_s3_bucket_versioning.legacy_state]
  # R15.19 / task 19.1. The filter is a key prefix: it also matches longer keys such as
  # crgomez/terraform.tfstate.backup. On 2026-12-20 the bucket held only this one key.
  # Date must be midnight UTC; 2026-12-29 is the first midnight after the 30-day trigger.
  # On the date S3 adds a delete marker; the version it covers becomes noncurrent and is
  # removed one day later. A date-based action keeps applying after the date while the rule
  # is Enabled, so anything written later under this prefix is expired too.
  rule {
    id     = "expire-legacy-state"
    status = "Enabled"
    filter {
      prefix = "crgomez/terraform.tfstate"
    }
    expiration {
      date = "2026-12-29T00:00:00Z"
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }
  # S3 does not accept Date and ExpiredObjectDeleteMarker in one Expiration element, so the
  # final delete marker (once it is the only version left) is removed by a second rule.
  rule {
    id     = "cleanup-legacy-state-marker"
    status = "Enabled"
    filter {
      prefix = "crgomez/terraform.tfstate"
    }
    expiration {
      expired_object_delete_marker = true
    }
  }
  rule {
    id     = "abort-incomplete-multipart-7d" # O-10; checkov CKV_AWS_300 requires a bucket-wide rule
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}
# Reusable pattern: rollback/ prefix retention (owner decision 2026-12-16). Not applied to any
# bucket yet. Because a bucket has exactly one lifecycle configuration, the pattern is a pair of
# rule blocks added to that bucket's existing aws_s3_bucket_lifecycle_configuration, not a
# separate resource or module (a second configuration resource would overwrite the first).
# Requires versioning on the bucket; keep the bucket-wide abort-incomplete-multipart-7d rule.
#
#   rule {
#     id     = "rollback-retain-30d"
#     status = "Enabled"
#     filter {
#       prefix = "rollback/" # trailing slash: matches rollback/... only
#     }
#     expiration {
#       days = 30 # current version gets a delete marker 30 days after it was written
#     }
#     noncurrent_version_expiration {
#       noncurrent_days = 1 # then permanently deleted 1 day later
#     }
#   }
#   rule {
#     id     = "rollback-expired-delete-markers"
#     status = "Enabled"
#     filter {
#       prefix = "rollback/"
#     }
#     expiration {
#       expired_object_delete_marker = true
#     }
#   }
#
# The bucket must be in managed_buckets (spacelift-iam.json) for AWS_Stack to plan and apply it.
