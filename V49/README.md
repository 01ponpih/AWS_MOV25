# AWS Uppgift 8 (v49), slutuppgift: hyresgästportal för Nordvik Fastigheter AB

**Namn:** Pontus Pihlström
**Kurs:** AWS, MOV25
**Datum:** 2026-12-02
**GitHub-repo:** https://github.com/01ponpih/AWS_MOV25, mappen `V49`

## Sammanfattning

Jag har byggt Nordviks hyresgästportal i WordPress på AWS i Stockholm, regionen `eu-north-1`. Allt skapas med CloudFormation i sju stackar och rullas ut med ett enda skript, `deploy-all.sh`. Portalen ligger bakom en lastbalanserare med servrar i två zoner, databasen finns i båda zonerna, filerna ligger på delad lagring, och backuper går till S3. Larm och budget går till driftmejlen.

Grunden är miljön jag byggde för Novatrix, men eftersom Nordvik har andra krav har jag gjort om delar av designen. De största skillnaderna står i avsnittet "Nordviks krav och mina val".

![alt text](Images/arkitektur.png)

---

# Del A: Dokumentation

## Tjänsterna jag använder

**Compute**
- **EC2** kör webbservrarna på t3.micro med Amazon Linux 2023, Apache och PHP. Varje server är en virtuell maskin som jag själv ansvarar för att patcha.
- **Auto Scaling** startar och tar bort servrar efter last och efter schema, och ersätter servrar som slutar svara. Servrarna beskrivs i en launch template, så varje ny server blir identisk.
- **Lambda** kör en liten sajtkoll var femte minut som frågar sajten utifrån och rapporterar till CloudWatch.

**Network**

*   **VPC** med två publika och två privata subnät i två Availability Zones. Internet Gateway och routingtabeller släpper ut trafik från de publika subnäten.
*   **Application Load Balancer** tar emot trafik från internet och fördelar den över servrarna i båda zonerna. Den gör health checks och tar bort servrar som inte svarar.
*   **S3 gateway endpoint** gör att trafik till S3 går inom AWS interna nät i stället för över internet. Den kostar inget.
*   **Security groups** fungerar som en brandvägg på resursnivå. De sitter direkt på en enskild server eller lastbalanserare och är *stateful*, vilket innebär att om vi tillåter inkommande trafik så släpps returtrafiken automatiskt igenom.
*   **NACL** är en brandvägg på subnätsnivå. Den är *stateless* och kräver att vi uttryckligen definierar regler för både inkommande och utgående trafik, men till skillnad från security groups kan den också användas för att uttryckligen neka trafik. Genom att använda båda får vi skydd i flera lager. En angripare måste först ta sig förbi NACL:en vid subnätets gräns och därefter security group-reglerna precis vid resursen.

**Storage**
- **RDS med MariaDB** är den hanterade databasen, med en standby i den andra zonen. Det kallas Multi-AZ.
- **EFS** är en delad filarea som alla servrar monterar på `wp-content`, så att uppladdade filer finns kvar när servrar byts ut.
- **S3** innehåller backuperna, med versionering och 30 dagars livscykel.
- **EBS** är serverns egen disk på 8 GB. Den innehåller inget som behöver sparas.

Dessutom använder jag **Secrets Manager** för lösenord så att de aldrig ligger i koden, **IAM** för behörigheter, **CloudWatch** för mätvärden, loggar, larm och dashboard, **SNS** för e-post och **Budgets** för kostnadskontroll.

## Virtualiseringsnivåerna

| Nivå | Vad det är | Exempel här | Jag ansvarar för |
|---|---|---|---|
| Virtuell maskin | En hel dator med eget operativsystem ovanpå en hypervisor | EC2 | Operativsystem, patchning, programvara, skalning |
| Container | Programmet och dess beroenden i ett paket som delar värdens kärna. Startar snabbt och är lätt att flytta | ECS med Fargate, ett planerat steg i delmoment 8 | Containerbilden och dess innehåll |
| Serverless | Ingen server att hantera alls. Koden körs när den behövs och jag betalar per körning | Lambda för sajtkollen, och RDS, ALB och EFS som hanterade tjänster | Bara koden och konfigurationen |

Ju längre ner i tabellen, desto mindre drift för Nordviks IT-drift, men desto mer måste programmet anpassas.

## Varför central monitorering behövs

I den här miljön startar och stoppar Auto Scaling servrar av sig själv, särskilt vid månadsskiftet. Det går inte att logga in på servern och titta, för det finns flera, de byter IP-adress och kan vara borta en timme senare. Loggarna ligger på serverns disk och försvinner när servern tas bort, ofta precis när man vill veta vad som hände.

Därför samlar jag mätvärden och loggar på ett ställe utanför servrarna:

- **CPU** visar om kapaciteten räcker. Samma mått styr skalningen, så larmet visar också om skalningen inte hänger med.
- **Minne och disk** syns inte utifrån i AWS, så de mäts av CloudWatch-agenten på servern. En full disk eller slut på minne tar ner en server utan förvarning, och då måste någon få veta innan det händer.
- **Loggar** från alla servrar går att söka i på ett ställe med Logs Insights, med en egen ström för varje server.
- **Larm** går till driftmejlen, så att IT-drift får veta att något är fel innan hyresgästerna märker det.

---

# Del B: Praktisk lösning

## Nordviks krav och mina val

| Krav hos Nordvik | Vad jag gjorde |
|---|---|
| Portalen ska överleva att en hel zon faller bort | Databasen är Multi-AZ, hos Novatrix var den Single-AZ. Taket i Auto Scaling är 6, så att alla servrar kan starta i den kvarvarande zonen. Testas med `zon-test.sh` |
| 120 besökare vid månadsskiftet, känt i förväg | Schemalagd uppskalning den 25:e till den 3:e, utöver target tracking |
| Tre personer administrerar, en konsult läser | Egen IAM-stack med en admin-roll som kräver MFA och rätt källnät, och en konsult som bara får läsa |
| Servrar får skriva och läsa backup men inte radera | Två lås, en IAM-policy och en bucket-policy. Bucketen är versionerad |
| Backup av både databas och filer i 30 dagar | Dagligt skript: databasdump och filkopia till S3 |
| Admin bara från kontorsnätet | Samma parameter, `AdminCidr`, styr SSH, `/wp-admin` på lastbalanseraren och admin-rollen |
| Budget 120 USD | Egen budget-stack med larm, skapas först |
| Allt i Sverige | All data och alla resurser i `eu-north-1`. Skriptet vägrar köra i någon annan region. Enda undantaget är budget-stacken, som måste ligga i `us-east-1` eftersom CloudFormation bara stöder Budgets där. Den innehåller bara en budgetregel och en e-postadress, ingen kunddata |

## Delmoment 1: Compute

Servrarna startas av en Auto Scaling-grupp från en launch template, utan färdig AMI. Allt WordPress behöver installeras av ett startskript, så en ny server blir identisk med de andra. Skriptet:

1. hämtar lösenorden från Secrets Manager och försöker igen om det behövs, eftersom IAM kan ta några sekunder,
2. monterar EFS på `wp-content` med TLS,
3. väntar på databasen,
4. installerar WordPress med WP-CLI. Ett lås på EFS gör att bara en server installerar åt gången. Alla servrar får samma WordPress-version och samma säkerhetsnycklar, som härleds från en gemensam hemlighet. Annars skulle inloggningen sluta fungera när man hamnar på en annan server,
5. startar CloudWatch-agenten,
6. säger till CloudFormation att servern är klar först när sajten svarar 200 lokalt.

Skulle något gå fel rullas uppdateringen tillbaka. En server i taget byts ut vid ändringar, utan avbrott.

Servrarna är t3.micro. Enligt Nordviks mätning klarar en sådan cirka 30 samtidiga besökare vid 70 procents CPU. Servrarna kräver IMDSv2 och diskarna är krypterade.

## Delmoment 2: IAM och minsta möjliga behörighet

Allt ligger i stacken `nordvik-iam`.

![alt text](Images/behorigheter.png)

- **IT-drift med tre personer** ligger i gruppen `nordvik-it-drift`. Gruppen får nästan ingenting själv, bara ta admin-rollen och hantera sin egen MFA. Rollen `nordvik-admin-role` har full behörighet men kan bara tas med MFA och från `AdminCidr`.
- **Extern konsult** ligger i `nordvik-extern-konsult`: läsrätt på EC2, RDS, lastbalanserare, Auto Scaling, larm och loggar. Jag lade till ett uttryckligt nej för att läsa S3-innehåll, hemligheter och nycklar. Då kan konsulten aldrig se backuper eller lösenord, även om en hanterad policy skulle ändras.
- **Webbservrarna** har rollen `nordvik-web-role` via en instansprofil. Ingen nyckel ligger på servern, rollen ger tillfälliga inloggningsuppgifter. Den får läsa sina tre hemligheter men inga andra, skicka mätvärden och loggar, och läsa och skriva i backup-bucketen under `db/` och `files/`. Radering är uttryckligen nekad.
- **Sajtkollen i Lambda** har en egen roll som bara får skriva mätvärden i sitt eget namespace.

Användarna skapas utan lösenord. Inloggningar skapas när personerna börjar, med kommandot `aws iam create-login-profile --password-reset-required`, så att inga lösenord hamnar i repot.

## Delmoment 3: Nätverk och säkerhet, flera lager

| Lager | Vad |
|---|---|
| Subnät | Lastbalanserare och servrar i publika subnät. Databas och EFS i privata subnät utan väg till internet |
| NACL | Eget regelverk per subnätstyp. De privata subnäten släpper bara in 3306 och 2049 från de publika subnäten |
| Security groups | Lastbalanserare: 80 från internet. Servrar: 80 bara från lastbalanserarens grupp, 22 bara från `AdminCidr`. Databas: 3306 bara från servrarnas grupp. EFS: 2049 bara från servrarnas grupp |
| Databas | `PubliclyAccessible: false`, krypterad, TLS används vid anslutning |
| Administration | SSH bara från `AdminCidr`. `/wp-admin` ger 403 från alla andra, genom en regel på lastbalanseraren. IAM-admin kräver MFA och `AdminCidr` |
| Data | EFS, EBS, RDS och S3 är krypterade. EFS och S3 nekar trafik utan TLS |
| Hemligheter | Secrets Manager, inget lösenord i kod eller på disk |

**Varför servrarna ligger i publika subnät.** De privata subnäten har ingen väg ut. För att servrar där ska kunna installera WordPress skulle jag behöva en NAT-gateway, som kostar cirka 37 USD i månaden per zon. Med två zoner skulle det ta mer än hälften av budgeten. Servrarna har i stället publika IP-adresser men släpper bara in det som nämns ovan, så de går inte att nå från internet annat än via lastbalanseraren. Det är en medveten avvägning mellan kostnad och säkerhet, och jag tar upp det under avgränsningar.

**Hur regeln ändras till kontorsnätet.** Under arbetet är `AdminCidr` min egen IP-adress, som hämtas automatiskt. Vid driftsättning körs samma skript igen med kontorsnätet, och CloudFormation uppdaterar bara det som ändrats: säkerhetsgruppen, NACL, lastbalanserarens regel och admin-rollens villkor.

```
ADMIN_CIDR=198.51.100.0/24 ALARM_EMAIL=<nordviks driftmejl> bash deploy-all.sh
```

**Om hyresgäster loggar in.** `/wp-login.php` är öppen, eftersom hyresgäster måste kunna logga in där. `/wp-admin/` är spärrat utanför kontoret, så inloggade hyresgäster utan administratörsrätt ser inte WordPress administrationsgränssnitt. Spärren kan stängas av med `RESTRICT_WP_ADMIN=false` om portalen kräver det.

## Delmoment 4: Lagring och databas

- **Databas:** RDS MariaDB 11.8, `db.t4g.micro`, i två zoner med automatisk failover. Lagringen är 20 GB. Databasen är 2 GB och växer 100 MB i månaden, och lagringen växer automatiskt upp till 100 GB. Lösenordet genereras av Secrets Manager.
- **Filer:** EFS monterat av alla servrar. Filer som inte öppnats på 30 dagar flyttas automatiskt till billigare lagring. Det är 20 GB i dag, och det växer med 500 MB i månaden.
- **Backup i 30 dagar, utanför servrarna:** Varje natt klockan 02 tar en server en databasdump som sparas i `db/` och kopierar uppladdade filer till `files/` i S3. Ett lås på EFS ser till att bara en server gör det. Dumparna raderas av S3 efter 30 dagar. Filkopian är versionerad, och tidigare versioner av filer sparas i 30 dagar. Filer som tas bort i WordPress ligger kvar i kopian, eftersom servrarna inte får radera. Det ser jag som en fördel för en backup.
- **Återställning:** För databasen hämtar man dumpen från `db/` och kör `gunzip -c dump.sql.gz | mysql ...` mot RDS. För filer kör man `aws s3 sync s3://<bucket>/files/ <mapp>`.
- RDS tar dessutom egna dagliga backuper. Under arbetet sparas de en dag och i drift sju dagar, eftersom ett konto med free plan inte tillåter längre lagringstid.

## Delmoment 5: Infrastruktur som kod

Allt provisioneras med CloudFormation, och repot är det enda som behövs för att återskapa miljön. Stackarna är uppdelade efter hur ofta de ändras och vem som ansvarar för dem:

| Stack | Innehåll |
|---|---|
| `nordvik-budget` | Budget och larm. Skapas först och ligger i `us-east-1` |
| `nordvik-natverk` | VPC, subnät, NACL, security groups, S3-endpoint |
| `nordvik-data` | RDS, EFS, backup-bucket |
| `nordvik-webb` | WordPress-hemligheter, loggrupper, agentens konfiguration |
| `nordvik-iam` | Grupper, användare, admin-roll, instansroll |
| `nordvik-skala` | Lastbalanserare, Auto Scaling, launch template, schema |
| `nordvik-overvakning` | SNS, larm, dashboard, sajtkoll |

Stackarna refererar till varandra via exporterade värden. Allt som kan variera är parametrar, till exempel IP-nät, e-post, storlekar och tröskelvärden. E-postadresser och IP-adresser skickas in vid deploy och finns inte i repot. Det som inte är kod är användarnas lösenord och MFA, som medvetet inte ska ligga i repot, och bekräftelsen av e-postprenumerationerna.

Skripten `deploy-all.sh`, `teardown-v49.sh`, `verify-v49.sh` och testskripten automatiserar utrullning, rivning och verifiering. `deploy-all.sh` kontrollerar först region, att mallarna är giltiga och att varje stack exporterar det nästa stack behöver.

## Delmoment 6: Skalbarhet och tillgänglighet

**Räkneexempel.** En server klarar cirka 30 besökare vid 70 % CPU. Vid mitt målvärde på 60 procents CPU blir det cirka 26 besökare per server. 120 besökare ger 4,6 servrar, alltså 5. Taket är 6.

- **Minst 2 servrar**, en i varje zon. Normalt är det 10 till 20 besökare, vilket en server klarar, men två krävs för att tåla att en zon faller bort.
- **Target tracking** på genomsnittlig CPU, mål 60 %. Det är under larmgränsen på 70 %, så skalningen hinner före larmet.
- **Schemalagd uppskalning:** den 25:e klockan 06 höjs golvet till 4 servrar, två i varje zon, och den 3:e klockan 06 sänks det igen. Månadsskiftet är känt, så servrarna finns redan när trafiken kommer och gruppen behöver inte vänta på att CPU ska stiga. Gruppen kan fortfarande skala över golvet upp till 6.
- **Zonbortfall:** lastbalanserarens health checks tar bort servrarna i den döda zonen, och Auto Scaling startar nya i den andra. Taket 6 räcker för 120 besökare även då. Databasen växlar till standby.
- **Health check** mot `/wp-login.php` kontrollerar hela kedjan från Apache och PHP till databasen, inte bara att Apache lever. Gruppen byter ut servrar som inte svarar.

## Delmoment 7: Central monitorering

CloudWatch-agenten på varje server skickar minne, disk och Apaches access- och error-logg till CloudWatch. Agentens konfiguration ligger i Parameter Store, så alla servrar får samma inställningar. Loggarna sparas i 14 dagar. Utan en gräns sparas de för alltid, och det kostar. Sajtkollen i Lambda körs var femte minut.

| Larm | Triggar när | Går till |
|---|---|---|
| `nordvik-cpu-hog` | CPU i gruppen över **70 %** i 5 minuter | Driftmejl |
| `nordvik-minne` | Minne över **80 %** på någon server | Driftmejl |
| `nordvik-disk` | Disk `/` över **80 %** på någon server | Driftmejl |
| `nordvik-unhealthy` | Minst en sjuk server i 3 minuter | Driftmejl |
| `nordvik-5xx` | 10 eller fler serverfel på 5 minuter | Driftmejl |
| `nordvik-sajtkoll` | Inget 200-svar från sajten två gånger i rad | Driftmejl |

Dashboarden `nordvik-drift` visar larmen först och därunder graferna. `loggar.sh` kör sökningar över alla servrarnas loggar, till exempel antal förfrågningar per statuskod och per server. Health checks från lastbalanseraren filtreras bort, annars blir siffrorna fel.

Mejlen skickas till den adress som anges vid deploy. Under arbetet är det min egen adress och i drift Nordviks driftmejl.

## Delmoment 8: Cloud native

Målet är att IT-drift ska lägga mindre tid på serverunderhåll. Jag föreslår den här ordningen. Varje steg ger något och inget kräver att man gör om allt.

| Steg | Vad | AWS-tjänster | Vinst | Pris att betala |
|---|---|---|---|---|
| 0, gjort | Hanterade tjänster i stället för egen drift, och serverlös sajtkoll | RDS, EFS, ALB, Secrets Manager, Lambda | Ingen databasserver eller filserver att sköta | Lite dyrare än att köra själv |
| 1 | Servrar byts ut i stället för att patchas. En ny AMI-version rullas ut med instance refresh | Auto Scaling, launch template | Patchning blir ett kommando och sker utan avbrott | Nästan ingenting |
| 2 | WordPress i container | ECR, ECS med Fargate, samma ALB, RDS och EFS | Inga servrar alls att patcha, snabbare uppstart, samma container överallt | Dyrare per timme än EC2 vid jämn last, och Nordvik måste bygga och uppdatera containerbilden |
| 3 | Statiska filer som bilder och dokument via CDN | S3 och CloudFront, med ett WordPress-tillägg | Mindre last på servrarna, så färre servrar behövs. Snabbare för användare | Kräver ett tillägg i WordPress. Portalen ska driftsättas som den är, så jag har inte byggt det |
| 4 | HTTPS och skydd mot attacker | ACM, WAF, Route 53 | Inloggningar skyddas när de skickas | Kräver ett domännamn |

Jag har inte byggt steg 2 till 4 utan bara beskrivit dem, eftersom tyngdpunkten ska ligga på infrastrukturen och portalen har få besökare. Steg 1 är det som ger mest för minst arbete, så jag skulle börja där.

## Kostnad, uppskattning

Priserna är ungefärliga för `eu-north-1` och ska kontrolleras mot AWS Pricing Calculator. Beräkningen gäller en normal månad med två servrar, plus två extra i åtta dagar vid månadsskiftet:

| Post | USD/månad |
|---|---|
| EC2: 2 × t3.micro dygnet runt | 16 |
| EC2: 2 extra servrar vid månadsskiftet, cirka 8 dygn | 5 |
| EBS, 8 GB per server | 2 |
| Application Load Balancer, timavgift och kapacitet | 23 |
| Publika IPv4-adresser för lastbalanserare och servrar | 17 |
| RDS `db.t4g.micro` Multi-AZ, inklusive lagring | 30 |
| EFS, 20 GB | 7 |
| S3 för backup | 2 |
| Secrets Manager, 3 hemligheter | 1 |
| CloudWatch för mått, larm och loggar | 5 |
| Datatrafik ut, cirka 156 GB varav 100 GB är gratis | 5 |
| **Summa** | **cirka 113** |

Det ryms under 120 USD, men marginalen är liten, cirka 6 procent. Budgeten larmar vid 80 % verklig kostnad, alltså 96 USD, och vid 100 % både som prognos och som verklig kostnad. Det som kostar mest är databasen i två zoner, lastbalanseraren och IPv4-adresserna. Det som går att ändra om det blir för dyrt:

- Man kan sänka golvet vid månadsskiftet från 4 till 2 med `MonthEndMinSize`. Det blir cirka 4 USD billigare men ger sämre beredskap.
- En NAT-gateway i stället för publika IP-adresser skulle bli dyrare, cirka 37 USD per zon, så jag valde bort det.
- Single-AZ för databasen sparar cirka 17 USD, men då uppfylls inte kravet att tåla en zon.

## Verifiering

Utskrifterna kommer från min egen deploy den 2 december 2026. Kontonummer och min IP-adress är maskerade som `123456789012` och `203.0.113.10`.

### Delmoment 5: Infrastruktur som kod: hela miljön från ett kommando

```
$ bash deploy-all.sh
== Validerar templates
   OK budget.yaml    OK natverk.yaml    OK data.yaml    OK webb.yaml
   OK iam.yaml       OK skala.yaml      OK overvakning.yaml
== 0/7 Stack nordvik-budget      Successfully created/updated stack - nordvik-budget
== 1/7 Stack nordvik-natverk     Successfully created/updated stack - nordvik-natverk
== 2/7 Stack nordvik-data        Successfully created/updated stack - nordvik-data
== 3/7 Stack nordvik-webb        Successfully created/updated stack - nordvik-webb
== 4/7 Stack nordvik-iam         Successfully created/updated stack - nordvik-iam
== 5/7 Stack nordvik-skala       Successfully created/updated stack - nordvik-skala
== Väntar på att 2 servrar ska bli healthy i target groupen (max 10 min)
   healthy: 2/2
== 6/7 Stack nordvik-overvakning Successfully created/updated stack - nordvik-overvakning
 KLART! Hela lösningen är utrullad som kod.
```

```
$ bash verify-v49.sh
== 1. CloudFormation-stackar
|  nordvik-overvakning |  CREATE_COMPLETE  |
|  nordvik-skala       |  CREATE_COMPLETE  |
|  nordvik-iam         |  CREATE_COMPLETE  |
|  nordvik-webb        |  CREATE_COMPLETE  |
|  nordvik-data        |  CREATE_COMPLETE  |
|  nordvik-natverk     |  CREATE_COMPLETE  |
```

Budget-stacken ligger i `us-east-1` och visas inte i den listan.

### Delmoment 3: Nätverk och säkerhet

Subnät, två publika och två privata i två zoner:

```
|  nordvik-private-a|  10.0.2.0/24  |  eu-north-1a  |  False |
|  nordvik-private-b|  10.0.4.0/24  |  eu-north-1b  |  False |
|  nordvik-public   |  10.0.1.0/24  |  eu-north-1a  |  True  |
|  nordvik-public-b |  10.0.3.0/24  |  eu-north-1b  |  True  |
```

Säkerhetsgrupperna, med protokoll, port från, port till och källa:

```
nordvik-alb-sg:   tcp  80    80    0.0.0.0/0
nordvik-web-sg:   tcp  80    80    sg-0ff9f2ef97edff357 (lastbalanserarens grupp)
                  tcp  22    22    203.0.113.10/32     (AdminCidr)
nordvik-db-sg:    tcp  3306  3306  sg-038d5c2963747b0e5 (servrarnas grupp)
nordvik-efs-sg:   tcp  2049  2049  sg-038d5c2963747b0e5 (servrarnas grupp)
```

Databasen, med identifierare, klass, motor, publik, krypterad, Multi-AZ, primär zon och standby-zon:

```
nordvik-db   db.t4g.micro   mariadb   False   True   True   eu-north-1b   eu-north-1a
```

Administration bara från `AdminCidr`. Lastbalanserarens regler och ett anrop till `/wp-admin` från min IP:

```
|  10      |  path-pattern            |  forward         |
|  20      |  path-pattern+source-ip  |  forward         |
|  30      |  path-pattern            |  fixed-response  |
|  default |                          |  forward         |
Sajten: HTTP 200
/wp-admin från din IP (ska inte ge 403): HTTP 302
```

### Delmoment 2: IAM

Admin-rollens villkor, lästa från rollens trust policy:

```
"Bool":      { "aws:MultiFactorAuthPresent": "true" },
"IpAddress": { "aws:SourceIp": "203.0.113.10/32" }
```

Simulerade behörighetstest med `aws iam simulate-principal-policy`:

```
server:   skriva backup (s3:PutObject db/)         allowed
server:   läsa backup (s3:GetObject files/)         allowed
server:   RADERA backup (s3:DeleteObject)           explicitDeny
server:   starta egen EC2 (ec2:RunInstances)        implicitDeny
konsult:  läsa instanser (ec2:DescribeInstances)    allowed
konsult:  läsa larm (cloudwatch:DescribeAlarms)     allowed
konsult:  läsa loggar (logs:GetLogEvents)           allowed
konsult:  stoppa server (ec2:TerminateInstances)    implicitDeny
konsult:  läsa backup (s3:GetObject)                explicitDeny
IT-drift: ta admin-rollen (sts:AssumeRole)          allowed
IT-drift: direkt ändra servrar (ec2:Terminate)      implicitDeny
```

### Delmoment 4: Lagring och backup

EFS är krypterat med en mount target per zon. Backup-bucketen har versionering, kryptering, blockerad publik åtkomst och livscykel:

```
|  fs-0523c025a8176dab5  |  True  |  bursting  |
|  fsmt-03950c9b9b453b4a3 |  eu-north-1b  |  available |
|  fsmt-0852d4c3913df02d1 |  eu-north-1a  |  available |

Enabled            (versionering)
AES256             (kryptering)
True True True True (blockerad publik åtkomst)
|  databasdumpar-sparas-30-dagar         |  db/    |  30   |  1   |
|  tidigare-filversioner-sparas-30-dagar |  files/ |  None |  30  |
```

Backupen körs på en server med `backup-nu.sh`. Servern försöker sedan radera en backupfil och nekas av bucketens policy:

```
$ KEY_FILE=~/.ssh/nordvik-key.pem bash backup-nu.sh
== 1. Kör backupen på 51.20.77.200
backup klar
== 2. Databasdumpar i S3 (sparas 30 dagar)
2026-12-02 13:02:26       7344 wordpress-20261202-120224.sql.gz
2026-12-02 13:33:50      20186 wordpress-20261202-123348.sql.gz
== 3. Filer i S3 (antal objekt och total storlek)
Total Objects: 445
   Total Size: 14877767
== 4. Servern försöker radera i bucketen (ska nekas)
delete failed: s3://nordvik-backup-01ponpih-01/db/wordpress-20261202-120224.sql.gz An error occurred (AccessDenied)
when calling the DeleteObject operation: User: arn:aws:sts::123456789012:assumed-role/nordvik-web-role/i-0138f60d2a114bbb5
is not authorized to perform: s3:DeleteObject on resource: "arn:aws:s3:::nordvik-backup-01ponpih-01/db/wordpress-20261202-120224.sql.gz"
with an explicit deny in a resource-based policy
Filen finns kvar: 7344    2026-12-02T12:02:26+00:00
```

### Delmoment 6: Skalbarhet och tillgänglighet

Gruppen med min, önskat, max och zoner, skalningsregeln och schemat för månadsskiftet:

```
Min 2   Desired 2   Max 6   zoner: eu-north-1b, eu-north-1a
i-0138f60d2a114bbb5  eu-north-1a  InService  Healthy
i-0694d6de5f006d5a4  eu-north-1b  InService  Healthy
nordvik-skala-CpuTargetTrackingPolicy-...  TargetTrackingScaling  60.0
|  0 6 25 * *  |  Europe/Stockholm  |  golv 4 |
|  0 6 3 * *   |  Europe/Stockholm  |  golv 2 |
```

**Lasttest** med `MODE=cpu bash lasttest.sh`, två processer per server i 15 minuter. Gruppen skalar ut av sig själv:

```
[13:34:40] Före lasten (min, desired, max): 2  2  6
[13:35:49] CPU(medel)=2%   desired=2  inService=2  healthy=2
[13:36:20] CPU(medel)=73%  desired=2  inService=2  healthy=2
[13:39:32] CPU(medel)=93%  desired=2  inService=2  healthy=2
[13:40:04] CPU(medel)=95%  desired=4  inService=4  healthy=2
[13:41:39] CPU(medel)=100% desired=4  inService=4  healthy=4
```

Efter ytterligare ett steg nådde gruppen taket på 6 servrar, där de två sista startades 12:50 UTC. När lasten tagit slut skalade gruppen ner igen till 2. Servrarna avslutades en i taget mellan 13:06 och 13:30 UTC.

**Zon-test** med `zon-test.sh`: alla servrar i zon 1b avslutas, gruppen får bara starta i zon 1a, och databasen tvingas växla till standby. En curl-loop mäter sajten varje sekund under tiden:

```
[14:30:10] Sajt: http://nordvik-alb-131252157.eu-north-1.elb.amazonaws.com/  Desired: 2  Healthy nu: 2
[14:30:11] Zonen som 'faller bort': eu-north-1b. Databasen: available  True  eu-north-1b  eu-north-1a
[14:30:18]    avslutar i-0694d6de5f006d5a4
[14:30:20] 2. Databasen tvingas växla till standby
[14:30:23] healthy=1/2  servrar i eu-north-1a=1  databas: rebooting
[14:30:40] healthy=1/2  servrar i eu-north-1a=2  databas: rebooting
[14:31:34] healthy=1/2  servrar i eu-north-1a=2  databas: available
[14:32:10] healthy=2/2  servrar i eu-north-1a=2  databas: available
[14:32:20] Återhämtad efter 119 s: 2 servrar healthy i eu-north-1a och databasen tillgänglig,
           utan manuell handpåläggning.
Svarskoder från curl-loopen under hela testet:
     96 200
      3 500
      1 000
Anrop som inte gav 200: 4 av 100  (14:30:36 till 14:30:39)
```

RDS egna händelser bekräftar att databasen växlade till standby i den andra zonen. Tiderna är UTC, och svensk tid är en timme mer:

```
$ aws rds describe-events --source-identifier nordvik-db --source-type db-instance --duration 180 --event-categories failover
2026-12-02T13:30:31  Multi-AZ instance failover started.
2026-12-02T13:31:04  Multi-AZ instance failover completed
```

Växlingen tog 33 sekunder. Zonuppgiften i `describe-db-instances` ändrades inte i testskriptets utskrift, troligen för att RDS uppdaterar den med fördröjning. Händelserna är beviset på att växlingen skedde.

Sajten svarade 200 på 96 av 100 anrop under hela förloppet. De fyra som misslyckades kom under några sekunder när databasen växlade. Auto Scaling startade en ersättare i den kvarvarande zonen utan att jag gjorde något.

### Delmoment 7: Central monitorering

Larmen med tröskelvärden, loggrupperna med lagringstid och sajtkollen:

```
|  nordvik-5xx       |  OK |  HTTPCode_Target_5XX_Count  |  10.0 |  300 |
|  nordvik-cpu-hog   |  OK |  CPUUtilization             |  70.0 |  300 |
|  nordvik-disk      |  OK |  disk_used_percent          |  80.0 |  300 |
|  nordvik-minne     |  OK |  mem_used_percent           |  80.0 |  300 |
|  nordvik-sajtkoll  |  OK |  Available                  |  1.0  |  300 |
|  nordvik-unhealthy |  OK |  UnHealthyHostCount         |  1.0  |  60  |

|  /nordvik/httpd/access  |  14 |
|  /nordvik/httpd/error   |  14 |

Sajtkoll (Lambda) körs för hand: {"ok": 1, "ms": 232}
```

Central loggning, en sökning över loggarna från båda servrarna med `loggar.sh`:

```
== Antal förfrågningar per statuskod (utan health checks)
404     4
200     33
302     1

== Antal förfrågningar per server (en logg-ström per server)
i-0694d6de5f006d5a4     20
i-0138f60d2a114bbb5     18
```

Larmkedjan testades med `larmtest.sh`, som sätter larmet i ALARM för hand:

```
[13:27:37] Sätter nordvik-cpu-hog i ALARM (test av larmkedjan)
[13:28:08] tillstånd: ALARM
[13:28:39] tillstånd: OK
|  2026-12-02T13:28:18  |  Alarm updated from ALARM to OK  |
|  2026-12-02T13:27:37  |  Alarm updated from OK to ALARM  |
```

Budgeten på högst 120 USD i månaden med tre larm:

```
|  nordvik-budget  |  120.0  |  USD  |  MONTHLY  |
|  ACTUAL     |  GREATER_THAN  |  80.0   |
|  FORECASTED |  GREATER_THAN  |  100.0  |
|  ACTUAL     |  GREATER_THAN  |  100.0  |
```

![alt text](<Images/Skärmbild 2026-12-02 145136.png>)

*VPC resource map: två publika och två privata subnät i två zoner, en route table för varje nivå, internet gateway och S3-endpoint.*

![alt text](<Images/Skärmbild 2026-12-02 145008.png>)

*Mejlen från larmkedjan: prenumerationsbekräftelsen, sedan ALARM och OK för `nordvik-cpu-hog` från lasttestet och `nordvik-unhealthy` från zon-testet.*

![alt text](<Images/Skärmbild 2026-12-02 145848.png>)

*Dashboarden `nordvik-drift`: larmen överst, sedan CPU, minne och disk, friska servrar där man ser hur gruppen växer till sex under lasttestet, förfrågningar, sajtkoll och statuskoder.*

### Rivning

När allt var dokumenterat körde jag `teardown-v49.sh`. Skriptet tömmer backup-bucketen på alla versioner, tar bort stackarna i omvänd ordning och kontrollerar sedan att inget som kostar pengar finns kvar:

```
   Tar bort nordvik-data (försök 1)...
   OK: nordvik-data borttagen
   Tar bort nordvik-natverk (försök 1)...
   OK: nordvik-natverk borttagen
   Tar bort nordvik-budget (försök 1)...
   OK: nordvik-budget borttagen
== Kontrollerar att inget som kostar pengar finns kvar
   ok: inga lastbalanserare
   ok: inga Auto Scaling-grupper
   ok: inga servrar
   ok: inga databaser
   ok: inga EFS-filsystem
   ok: inga larm
   ok: inga loggrupper
   ok: inga Lambda-funktioner
   ok: inga agentparametrar
   ok: inga IAM-grupper
   ok: inga IAM-roller
   ok: inga budgetar
Klart. Allt är borta (VPC, subnät, hemligheter, larm, SNS, dashboard, IAM och bucket togs bort).
```

Första försöket stoppade när bucketen skulle tömmas: listan med objektversioner blev för lång som kommandoradsargument i Git Bash på Windows. Jag ändrade skriptet så att listan skrivs till en fil, och andra körningen gick igenom.

## Avgränsningar och kända begränsningar

- **Sajten körs över HTTP.** En riktig portal behöver HTTPS med ett ACM-certifikat, en HTTPS-lyssnare och omdirigering. Det kräver ett domännamn som jag inte har, och det är den största bristen. Tills det finns är lösenord otillräckligt skyddade när de skickas.
- **Servrarna ligger i publika subnät** av kostnadsskäl, som delmoment 3 förklarar. Med större budget hade jag lagt dem i privata subnät bakom en NAT-gateway.
- Admin-rollens villkor för MFA och IP-adress har jag verifierat genom att läsa rollens trust policy och simulera behörigheter, inte genom att logga in som en användare.
- Databasen har `DeletionPolicy: Delete` så att rivningen blir fullständig. I drift ska den vara `Snapshot`.
- Filbackupen är en kopia, inte en tidpunktsåterställning av hela EFS. Om Nordvik behöver det skulle jag lägga till AWS Backup.
- Återställning av databas och filer är dokumenterad men inte automatiserad.
- Konton med free plan tillåter inte alltid fler än en dags RDS-backup eller Multi-AZ. Då kan `DB_BACKUP_DAYS` och `MULTI_AZ` sättas vid deploy.
- SNS-prenumerationen måste bekräftas via länken i mejlet, och det måste göras om efter varje ny deploy.
- Databasväxlingen vid zonbortfall gav några sekunders avbrott, 4 av 100 anrop i testet, eftersom WordPress inte kan nå databasen medan den växlar.
- `lasttest.sh`, `failover-test.sh` och `zon-test.sh` använder `date -d` och är testade i Git Bash, inte på macOS.

## Hur man kör

```
ALARM_EMAIL=<din-adress> KEY_NAME=nordvik-key bash deploy-all.sh    # ca 25 till 30 minuter, RDS tar längst
bash verify-v49.sh                                                    # samla bevis
bash loggar.sh
bash larmtest.sh
KEY_FILE=~/.ssh/nordvik-key.pem bash backup-nu.sh
MODE=cpu KEY_FILE=~/.ssh/nordvik-key.pem bash lasttest.sh
bash zon-test.sh
bash teardown-v49.sh                                                  # rensar allt
```

## Bilaga: kod

`budget.yaml`, `natverk.yaml`, `data.yaml`, `webb.yaml`, `iam.yaml`, `skala.yaml`, `overvakning.yaml`, `deploy-all.sh`, `teardown-v49.sh`, `verify-v49.sh`, `backup-nu.sh`, `lasttest.sh`, `failover-test.sh`, `zon-test.sh`, `loggar.sh` och `larmtest.sh` finns i repot (mappen `V49`) och bifogas i sin helhet sist i PDF:en, som kopierbar text i monospace.