environment           = "staging"
region                = "us-east-1"
instance_type         = "t3.micro"
architecture          = "x86_64"
log_retention_days    = 7
allowed_ingress_cidrs = ["0.0.0.0/0"] # tighten to your office/VPN CIDR if desired
log_level             = "debug"
