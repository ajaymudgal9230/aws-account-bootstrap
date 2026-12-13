# AWS Account Bootstrap

Automated 3-stage bootstrapper solving the Terraform remote-backend chicken-and-egg problem for newly vended AWS accounts:

1. **Stage 1 (Local Bootstrap):** Provisions a KMS-encrypted, versioned S3 state bucket and DynamoDB lock table using local state.
2. **Stage 2 (State Migration & Verification):** Switches to the S3 backend via `-backend-config`, migrates local state (`terraform init -migrate-state -force-copy`), verifies the state object in S3 via `aws s3api head-object`, and removes local state files.
3. **Stage 3 (GitHub Actions OIDC):** Deploys the GitHub OIDC identity provider and scoped IAM deployment role directly into the remote S3 backend.
