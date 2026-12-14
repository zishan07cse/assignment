environment           = "production"
region                = "us-east-1"
instance_type         = "t3.small"
architecture          = "x86_64"
log_retention_days    = 30
allowed_ingress_cidrs = ["0.0.0.0/0"]
log_level             = "info"
root_volume_gb        = 16
