# Terraform soll den offiziellen AWS-Provider von HashiCorp benutzen
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Der State liegt nicht mehr lokal, sondern in einem S3-Bucket,
  # damit dein Mac und GitHub Actions denselben Stand sehen
  backend "s3" {
    bucket       = "tfstate-andrij-12345" # <-- durch deinen Bucket-Namen ersetzen
    key          = "workshop-3/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true # sperrt den State, solange jemand daran arbeitet
  }
}

# Verbindung zu AWS in us-east-1. Die Zugangsdaten kommen lokal aus ~/.aws/credentials
# und in GitHub Actions aus Umgebungsvariablen (Secrets)
provider "aws" {
  region = "us-east-1"
}

# Wie viele Webserver erstellt werden sollen
variable "instance_count" {
  type    = number
  default = 2
}

# Zwei Availability Zones, weil ein Load Balancer mindestens zwei Subnets in verschiedenen Zonen braucht
locals {
  azs = ["us-east-1a", "us-east-1b"]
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

# Eigenes privates Netzwerk mit dem Adressbereich 10.0.0.0 bis 10.0.255.255
resource "aws_vpc" "main" {
  cidr_block = "10.0.0.0/16"

  tags = {
    Name = "ws3-vpc"
  }
}

# Internet Gateway: verbindet die VPC mit dem Internet
resource "aws_internet_gateway" "gw" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "ws3-igw"
  }
}

# Route Table: Verkehr, der ins Internet soll (0.0.0.0/0), geht über das Internet Gateway
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.gw.id
  }

  tags = {
    Name = "ws3-route-table"
  }
}

# Zwei Subnets (10.0.1.0/24 und 10.0.2.0/24), je eines pro Availability Zone
resource "aws_subnet" "public" {
  count             = length(local.azs)
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.${count.index + 1}.0/24"
  availability_zone = local.azs[count.index]

  tags = {
    Name = "ws3-subnet-${count.index + 1}"
  }
}

# Verknüpft beide Subnets mit der Route Table, damit sie ins Internet kommen
resource "aws_route_table_association" "public" {
  count          = length(aws_subnet.public)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# Firewall für den Load Balancer: HTTP von überall rein, alles raus
resource "aws_security_group" "lb" {
  name        = "ws3-lb-sg"
  description = "Allow HTTP from the internet to the load balancer"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "ws3-lb-sg"
  }
}

# Firewall für die Webserver: HTTP nur vom Load Balancer, raus alles (für apt-get)
resource "aws_security_group" "web" {
  name        = "ws3-web-sg"
  description = "Allow HTTP only from the load balancer"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.lb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "ws3-web-sg"
  }
}

# Mehrere Webserver (Anzahl aus var.instance_count), abwechselnd auf die beiden Subnets verteilt
resource "aws_instance" "web" {
  count                       = var.instance_count
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = "t2.micro"
  subnet_id                   = aws_subnet.public[count.index % length(aws_subnet.public)].id
  vpc_security_group_ids      = [aws_security_group.web.id]
  associate_public_ip_address = true # nötig, damit apt-get Apache aus dem Internet laden kann

  # Installiert Apache; jede Seite zeigt ihre Servernummer, damit man die Lastverteilung sieht
  user_data = <<-EOF
    #!/bin/bash
    sudo apt-get update
    sudo apt-get install -y apache2
    sudo systemctl start apache2
    sudo systemctl enable apache2
    echo "<h1>Hello World from Server ${count.index + 1}</h1>" | sudo tee /var/www/html/index.html
  EOF

  # Erst starten, wenn das Routing ins Internet steht, sonst schlägt apt-get evtl. fehl
  depends_on = [aws_route_table_association.public]

  tags = {
    Name = "ws3-webserver-${count.index + 1}"
  }
}

# Der Load Balancer: öffentlich erreichbar, verteilt Anfragen auf die Webserver
resource "aws_lb" "web" {
  name               = "ws3-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.lb.id]
  subnets            = aws_subnet.public[*].id
}

# Target Group: die Gruppe von Servern, an die der Load Balancer weiterleitet
resource "aws_lb_target_group" "web" {
  name     = "ws3-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id

  # Prüft regelmäßig, ob ein Server antwortet; nur gesunde Server bekommen Anfragen
  health_check {
    path    = "/"
    matcher = "200"
  }
}

# Hängt jeden Webserver in die Target Group ein
resource "aws_lb_target_group_attachment" "web" {
  count            = var.instance_count
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.web[count.index].id
  port             = 80
}

# Listener: nimmt am Load Balancer Anfragen auf Port 80 an und leitet sie an die Target Group
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.web.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

# Gibt die DNS-Adresse des Load Balancers aus
output "lb_dns_name" {
  value = aws_lb.web.dns_name
}

# Fertiger Link zum Anklicken
output "url" {
  value = "http://${aws_lb.web.dns_name}"
}
