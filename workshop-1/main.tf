# Terraform soll den offiziellen AWS-Provider von HashiCorp benutzen
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

# Verbindung zu AWS: Region us-east-1, Zugangsdaten aus ~/.aws/credentials
provider "aws" {
  region                   = "us-east-1"
  shared_credentials_files = ["~/.aws/credentials"]
  profile                  = "default"
}

# Holt die Standard-VPC, die es in jedem AWS-Account schon gibt (wird nicht neu erstellt)
data "aws_vpc" "default" {
  default = true
}

# Sucht das neueste offizielle Ubuntu-24.04-Image von Canonical
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Account-ID von Canonical (Hersteller von Ubuntu)

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

# Firewall für den Server: HTTP rein erlauben, alles raus erlauben
resource "aws_security_group" "web" {
  name        = "web-sg"
  description = "Allow HTTP inbound, all outbound"
  vpc_id      = data.aws_vpc.default.id

  # Eingehend: Port 80 (HTTP) von überall
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Ausgehend: alles erlaubt (z. B. damit apt-get Pakete laden kann)
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Die virtuelle Maschine (EC2), auf der Apache läuft
resource "aws_instance" "web" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = "t2.micro"
  vpc_security_group_ids      = [aws_security_group.web.id]
  associate_public_ip_address = true

  # Skript, das beim ersten Start automatisch ausgeführt wird: installiert und startet Apache
  user_data = <<-EOF
    #!/bin/bash
    sudo apt-get update
    sudo apt-get install -y apache2
    sudo systemctl start apache2
    sudo systemctl enable apache2
    echo "<h1>Hello World</h1>" | sudo tee /var/www/html/index.html
  EOF

  tags = {
    Name = "terraform-webserver"
  }
}

# Gibt nach dem Deployment die öffentliche DNS-Adresse der Instanz aus
output "public_dns" {
  value = aws_instance.web.public_dns
}

# Fertiger Link zum Anklicken
output "url" {
  value = "http://${aws_instance.web.public_dns}"
}
