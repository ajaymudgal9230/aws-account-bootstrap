data "aws_caller_identity" "current" {}

locals {
  account_id  = data.aws_caller_identity.current.account_id
  bucket_name = "tfstate-${var.environment}-${local.account_id}-${var.aws_region}"
  table_name  = "tflock-${var.environment}-${local.account_id}"
}
