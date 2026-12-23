# AWS Application Load Balancer with Two EC2 Web Servers

I deployed two EC2 web servers behind an internet-facing Application Load Balancer (ALB) on AWS. Each server runs Nginx and returns different content ("server 1" and "server 2"), so refreshing the load balancer's DNS name shows traffic being distributed between them. The instances only accept HTTP traffic from the load balancer itself — they are not reachable directly from the internet.

![Both targets healthy](screenshots/13-targets-healthy.png)

## Architecture

```
Visitor
   |
   |  HTTP 80
   v
Application Load Balancer (WEB-ALB)
   |  Listener: HTTP 80 -> forward to target group
   |
   +----> EC2 instance EC21 (eu-north-1a)  Nginx -> "server 1"
   |
   +----> EC2 instance EC22 (eu-north-1b)  Nginx -> "server 2"

Target group health checks: HTTP GET / on port 80, success code 200
```

## What I built

| Component | Configuration |
| --- | --- |
| Region | Europe (Stockholm), `eu-north-1` |
| EC2 instances | Two Amazon Linux 2023 instances in different Availability Zones |
| Web server | Nginx, installed and started automatically with EC2 user data |
| Load balancer | `WEB-ALB`, internet-facing, HTTP listener on port 80 |
| Target group | Instance targets on port 80, health check `GET /`, success code 200 |
| ALB security group | Inbound HTTP 80 from anywhere (`0.0.0.0/0`), outbound all traffic |
| EC2 security group | Inbound HTTP 80 **from the ALB security group only** — no direct public access |

## How I built it

### Step 1 — Launch two EC2 instances with user data

I launched two Amazon Linux 2023 instances in the same VPC but different Availability Zones (`eu-north-1a` and `eu-north-1b`), so the setup survives a single AZ failure. Instead of installing Nginx by hand, I used EC2 user data so each instance configured itself on first boot:

```bash
#!/bin/bash
dnf install -y nginx
echo "server 1" > /usr/share/nginx/html/index.html
systemctl enable --now nginx
```

The second instance used the same script with `"server 2"`. Giving each server different content is what makes load balancing visible when testing.

![EC2 user data](screenshots/02-ec2-user-data.png)

### Step 2 — Create the Application Load Balancer

I created an internet-facing ALB named `WEB-ALB` with an HTTP listener on port 80, and selected public subnets in two Availability Zones so the load balancer has a node in each AZ.

![Creating the load balancer](screenshots/03-create-alb.png)

![ALB Availability Zones and subnets](screenshots/04-alb-az-subnets.png)

### Step 3 — Create the target group and register the instances

I created a target group for instance targets on port 80, with health checks using HTTP `GET /` and success code 200. The ALB only sends traffic to targets that pass these checks.

![Target group and health check settings](screenshots/05-target-group-health-checks.png)

I then registered both EC2 instances as targets on port 80.

![Registering targets](screenshots/06-register-targets.png)

![Target group created](screenshots/07-target-group-created.png)

### Step 4 — Lock down the security groups

This is the part that makes the design secure rather than just working:

- **ALB security group (`ALB.SG`)** — allows inbound HTTP 80 from anywhere, because the load balancer is the public entry point.
- **EC2 security group** — allows inbound HTTP 80 only from the ALB security group. Referencing the ALB's security group (instead of an IP range) means the instances accept traffic from the load balancer and nothing else, even though they sit in public subnets.

![ALB security group](screenshots/08-alb-security-group.png)

![EC2 security group rule sourced from the ALB](screenshots/09-ec2-sg-from-alb.png)

### Step 5 — Point the listener at the target group

The HTTP 80 listener's default action forwards all traffic to the target group.

![Listener forwarding rule](screenshots/12-listener-forwarding.png)

## Troubleshooting

This project did not work first time, and fixing it taught me more than the build itself. I kept a log as I went; the key issues were:

### 503 Service Temporarily Unavailable

Opening the ALB DNS name returned a 503. A 503 from an ALB means there are no healthy targets available, so I checked whether the instances were actually registered in the target group the listener was forwarding to.

### Both targets unhealthy — "Health checks failed"

Both instances showed as unhealthy. I worked through the checks in order:

1. **Health check settings** — protocol HTTP, path `/`, port 80, success code 200. These were correct, so I left them alone.
2. **Security groups** — confirmed the instance security group allowed HTTP 80 from the ALB security group.
3. **Is Nginx actually running?** — this turned out to be the real problem (see below).

### 502 Bad Gateway

![502 Bad Gateway](screenshots/10-502-bad-gateway.png)

The ALB could reach the instances but got an invalid response, which pointed at the web server rather than the network. I checked the instance system log and found `enable: usage` and `Failed to run module scripts-user` — the `systemctl enable --now nginx` line in my user data had been mistyped/split, so Nginx was installed but never started.

The important lesson: **user data only runs on first boot**. Editing it afterwards does nothing, so the fix was to relaunch the instance with the corrected script rather than trying to patch the running one.

![Instance system log showing the user data failure](screenshots/11-instance-system-log.png)

### One target healthy, one still failing

After relaunching, one server became healthy and every refresh showed "server 1" — the ALB correctly refused to send traffic to the unhealthy target. The second instance had no public IP address, so its user data could not download Nginx (there was no NAT gateway in this setup, by design). I relaunched it in a public subnet in the other AZ with a public IP auto-assigned — the public IP is only for outbound downloads; inbound access is still restricted to the ALB by the security group.

### Result

Both targets passed their health checks:

![Both targets healthy](screenshots/13-targets-healthy.png)

![ALB resource map](screenshots/14-resource-map.png)

## Testing

Refreshing the ALB DNS name alternates between the two servers, confirming traffic is being distributed:

![Server 1 responding through the ALB](screenshots/15-server-1.png)

![Server 2 responding through the ALB](screenshots/16-server-2.png)

| Test | Expected result | Result |
| --- | --- | --- |
| Open the ALB DNS name | A web page loads | Passed |
| Refresh repeatedly | Content alternates between "server 1" and "server 2" | Passed |
| Target group health | Both targets show Healthy | Passed |
| Direct access to instances | Blocked — only the ALB security group is allowed inbound | Passed by design |

## What I learned

- An ALB only routes to **healthy** targets, so health check status is the first place to look when a load balancer misbehaves: 503 usually means no healthy targets, 502 usually means the target responded badly.
- **User data runs once, on first boot.** A typo there means relaunching, not editing.
- Instances need an outbound internet path (public IP or NAT gateway) to download packages during bootstrap.
- Security groups can reference other security groups, which is how you make instances reachable *only* through a load balancer.
- Spreading instances and ALB nodes across Availability Zones removes a single point of failure.
- Keeping a troubleshooting log as I went made the final write-up — and the fixes — much easier.

## Cost notes and cleanup

- The ALB, EC2 instances and public IPv4 addresses all incur hourly charges while they exist.
- To clean up: delete the load balancer and target groups, then terminate all instances (including any failed/replaced ones) so nothing is left running.

## Full screenshot gallery

Additional console evidence from the build and testing:

![ALB listeners and rules](screenshots/17-alb-listeners-rules.png)

![ALB network mapping](screenshots/18-alb-network-mapping.png)

![Editing the ALB security groups](screenshots/19-edit-alb-security-groups.png)

![Instance security group association](screenshots/20-instance-security-group.png)

![Reviewing registered targets](screenshots/21-review-targets.png)

![Launch template with user data](screenshots/22-launch-template-user-data.png)

![Server 1 on refresh](screenshots/23-server-1-refresh.png)

![Server 1 again on a later refresh](screenshots/24-server-1-again.png)

![Final resource map](screenshots/25-resource-map-final.png)

![ALB details and security tab](screenshots/26-alb-details-security.png)

![Final network mapping](screenshots/27-network-mapping-final.png)

![Security groups list](screenshots/28-security-groups-list.png)
