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

# Sucht das neueste offizielle Ubuntu-24.04-Image von Canonical
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Account-ID von Canonical (Hersteller von Ubuntu)

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

# 1. Eigenes privates Netzwerk mit dem Adressbereich 10.0.0.0 bis 10.0.255.255
resource "aws_vpc" "main" {
  cidr_block = "10.0.0.0/16"

  tags = {
    Name = "ws2-vpc"
  }
}

# 2. Internet Gateway: verbindet die VPC mit dem Internet
resource "aws_internet_gateway" "gw" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "ws2-igw"
  }
}

# 3. Route Table: Verkehr, der ins Internet soll (0.0.0.0/0), geht über das Internet Gateway
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.gw.id
  }

  tags = {
    Name = "ws2-route-table"
  }
}

# 4. Subnet: kleiner Teilbereich der VPC (10.0.1.0 bis 10.0.1.255), in dem der Server läuft
resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.1.0/24"
  availability_zone = "us-east-1a"

  tags = {
    Name = "ws2-subnet"
  }
}

# 5. Verknüpft das Subnet mit der Route Table, damit es ins Internet kommt
resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# 6. Firewall für den Server: HTTP rein erlauben, alles raus erlauben
resource "aws_security_group" "web" {
  name        = "ws2-web-sg"
  description = "Allow HTTP inbound, all outbound"
  vpc_id      = aws_vpc.main.id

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

  tags = {
    Name = "ws2-web-sg"
  }
}

# 7. Netzwerkkarte mit der festen privaten IP 10.0.1.50 im Subnet, geschützt durch die Security Group
resource "aws_network_interface" "web" {
  subnet_id       = aws_subnet.public.id
  private_ips     = ["10.0.1.50"]
  security_groups = [aws_security_group.web.id]

  tags = {
    Name = "ws2-eni"
  }
}

# 8. Elastic IP: feste öffentliche IP, die auf die private IP der Netzwerkkarte zeigt
resource "aws_eip" "web" {
  domain                    = "vpc"
  network_interface         = aws_network_interface.web.id
  associate_with_private_ip = "10.0.1.50"

  # Eine öffentliche IP funktioniert erst, wenn das Internet Gateway existiert
  depends_on = [aws_internet_gateway.gw]

  tags = {
    Name = "ws2-eip"
  }
}

# 9. Die virtuelle Maschine (EC2), auf der Apache läuft
resource "aws_instance" "web" {
  ami           = data.aws_ami.ubuntu.id
  instance_type = "t2.micro"

  # Benutzt die Netzwerkkarte von oben als Hauptnetzwerkkarte
  primary_network_interface {
    network_interface_id = aws_network_interface.web.id
  }

  # Skript, das beim ersten Start automatisch ausgeführt wird: installiert und startet Apache
  user_data = <<-EOF
    #!/bin/bash
    sudo apt-get update
    sudo apt-get install -y apache2
    sudo systemctl start apache2
    sudo systemctl enable apache2
    echo "<h1>Hello World</h1>" | sudo tee /var/www/html/index.html
  EOF

  # Erst starten, wenn die öffentliche IP dran ist, sonst hat apt-get evtl. noch kein Internet
  depends_on = [aws_eip.web]

  tags = {
    Name = "ws2-webserver"
  }
}

# Gibt nach dem Deployment die öffentliche IP-Adresse des Servers aus
output "public_ip" {
  value = aws_eip.web.public_ip
}

# Fertiger Link zum Anklicken
output "url" {
  value = "http://${aws_eip.web.public_ip}"
}
