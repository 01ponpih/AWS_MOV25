# AWS Uppgift 7 (v48) - Monitorering och cloud native

**Namn:** Pontus Pihlström
**Kurs:** AWS, MOV25
**Datum:** 2026-12-01
**GitHub-repo:** https://github.com/01ponpih/AWS_MOV25

## Sammanfattning

Jag har byggt ut miljön från v47 med central övervakning. Servrarna skickar nu minne, disk och Apache-loggar till CloudWatch, sex larm skickar e-post när något går fel, och en liten Lambda kollar sajten utifrån var femte minut. Allt skapas med CloudFormation och deployas med ett enda skript (`deploy-all.sh`). Det enda manuella steget är att bekräfta e-postprenumerationen i SNS.

## Varför central övervakning behövs

I v47 startar och stoppar Auto Scaling servrar av sig själv. Då går det inte längre att logga in på "servern" och titta, för det finns flera, de byter IP och de kan vara borta en timme senare. Loggarna ligger på instansens disk och försvinner när instansen tas bort, ofta precis när man vill veta vad som hände.

Därför samlar jag allt på ett ställe utanför servrarna:

- **Larm på gruppen, inte på en server.** Jag vill veta att tjänsten mår dåligt, inte att just i-0abc är hög.
- **Loggar överlever servrarna** och går att söka i på ett ställe.
- **Samma mätvärden styr skalningen.** CPU-larmet och skalningsregeln bygger på samma data, så man ser om skalningen hänger med.

## Så är det byggt

Fem stackar, där de fyra första är i princip som i v47:

| Stack | Innehåll |
|---|---|
| `novatrix-natverk` | VPC, subnät, säkerhetsgrupper |
| `novatrix-data` | RDS och EFS  |
| `novatrix-webb` | IAM-roll (nu med rätt för CloudWatch-agenten), agentens konfiguration i Parameter Store, loggrupper |
| `novatrix-skala` | ALB och Auto Scaling. Servrarna installerar och startar agenten vid uppstart |
| `novatrix-overvakning`| SNS-topic, sex larm, dashboard och sajtkoll (Lambda) |

Övervakningen ligger i en egen stack. Den byggs sist och rivs först, så den kan ändras utan att röra servrar eller databas.

**Mätvärden och loggar.** AWS ser CPU och nätverk utifrån, men inte hur mycket minne eller diskutrymme som används inne i servern. Det mäter CloudWatch-agenten (mått för minne och disk på `/`). Agentens konfiguration ligger i Parameter Store, så alla servrar får samma inställningar. Apache access- och error-loggen går till `/novatrix/httpd/access` och `/novatrix/httpd/error`, med en log stream per server. Lagringstid är 14 dagar, annars sparas loggar för alltid och kostar pengar.

**Larm** (alla går till samma SNS-topic som skickar e-post; adressen anges vid deploy och finns inte i repot):

| Larm | Triggar när | Varför |
|---|---|---|
| `cpu-hog` | CPU i gruppen över 70 % (5 min) | Skalningen startar vid 50 %, så 70 betyder att den inte hänger med |
| `minne` | Minne över 85 % på någon server | Agentens mått |
| `disk` | Disk `/` över 85 % på någon server | Agentens mått |
| `unhealthy` | Minst en sjuk server i 3 minuter | Från lastbalanseraren |
| `5xx` | 10 eller fler serverfel på 5 minuter | Besökarna ser fel |
| `sajtkoll` | Inget 200-svar två kontroller i rad | Fångar fel som de andra missar, t.ex. hela sajten nere |

Tröskelvärdena är parametrar i stacken och kan ändras vid deploy. Dashboarden `novatrix-drift` visar larmen först och därunder graferna (CPU, minne, disk, friska servrar, förfrågningar, svarstid).

**Sök i loggarna.** `loggar.sh` kör Logs Insights-frågor mot loggrupperna, till exempel antal förfrågningar per statuskod och per server. Health checks från lastbalanseraren filtreras bort, annars blir siffrorna fel.

## Cloud native

**Det som är gjort: sajtkollen som Lambda.** Funktionen körs av EventBridge var femte minut, hämtar sajten som en besökare och skickar resultatet till CloudWatch. Den ligger utanför servrarna och larmar även om hela gruppen är nere. Den kostar nästan ingenting och jag behöver inte patcha eller underhålla någon server för den.

**Strategi för nästa steg: WordPress i containrar (ECS Fargate).** Jag har inte byggt det, bara planerat:

- Bygg en container med Apache, PHP och WordPress och lägg den i ECR.
- Kör den på Fargate bakom samma ALB. Databasen (RDS) och `wp-content` (EFS) behålls som de är.
- Skalningen styrs av samma mått och larm som idag.

| | Fördel | Nackdel |
|---|---|---|
| Skalbarhet | Nya containrar startar snabbare än EC2-servrar (en minut eller mindre) | Man måste få bilden och inställningarna rätt först |
| Kostnad | Betalar bara för det som körs, bra vid ojämn last | Dyrare per timme än EC2 vid jämn last |
| Drift | Ingen OS-patchning, samma container överallt | Man måste bygga och uppdatera bilden själv, och det är en större ombyggnad |

Jag valde att inte flytta WordPress nu. Det är mycket omarbete för en sajt med låg last, och den nuvarande lösningen med EC2 i en Auto Scaling-grupp fungerar och är övervakad. Lambda-delen visar principen i liten skala.

**Kan förbättras senare:** Composite Alarms, så att man bara får mail när flera saker stämmer samtidigt (t.ex. "sajten nere och CPU hög"), för att minska onödiga larm.

## Verifiering

Utskrifter och skärmdumpar kommer från min egen deploy (kontonummer maskerat).

**1. Deployen (deploy-all.sh):**
    == 1/5 Stack novatrix-natverk
    Successfully created/updated stack - novatrix-natverk
    == 2/5 Stack novatrix-data (RDS tar ca 5-10 min)
    Successfully created/updated stack - novatrix-data
    == 3/5 Stack novatrix-webb (roll med agentpolicy, hemligheter, agentens konfiguration, loggrupper)
    Successfully created/updated stack - novatrix-webb
    == 4/5 Stack novatrix-skala (ALB + Auto Scaling; servrarna installerar WordPress och CloudWatch-agenten)
    Successfully created/updated stack - novatrix-skala
    == Väntar på att 2 servrar ska bli healthy i target groupen (max 10 min)
       healthy: 2/2
    == 5/5 Stack novatrix-overvakning (SNS, larm, dashboard, sajtkoll)
    Successfully created/updated stack - novatrix-overvakning

**2. Verifiering av stackar, larm, loggar och serverless (verify-v48.sh):**
    == 1. CloudFormation-stackar
    |  novatrix-overvakning |  CREATE_COMPLETE  |
    |  novatrix-skala       |  CREATE_COMPLETE  |
    |  novatrix-webb        |  CREATE_COMPLETE  |
    |  novatrix-data        |  CREATE_COMPLETE  |
    |  novatrix-natverk     |  CREATE_COMPLETE  |
    
    == 2. Larm
    |  novatrix-5xx        |  OK |
    |  novatrix-cpu-hog    |  OK |
    |  novatrix-disk       |  OK |
    |  novatrix-minne      |  OK |
    |  novatrix-sajtkoll   |  OK |
    |  novatrix-unhealthy  |  OK |
    
    == 3. Loggrupper (14 dagars retention)
    |  /novatrix/httpd/access  |  14 |
    |  /novatrix/httpd/error   |  14 |
    
    == 4. Serverless sajtkoll
    {"ok": 1, "ms": 152}
    
    == 5. SNS-prenumeration
    |  email|  arn:aws:sns:eu-north-1:123456789012:novatrix-larm:... |

**3. Central loggning (loggar.sh):**
    == Förfrågningar per statuskod   (/novatrix/httpd/access, senaste 60 min)
    200     50
    404     1
    
    == Förfrågningar per server   (/novatrix/httpd/access, senaste 60 min)
    i-012517d5bef8bbd9d     26
    i-070e423b49e1c7e80     25
    
    == Senaste error-raderna   (/novatrix/httpd/error, senaste 60 min)
    2026-12-01 15:55:43.337 i-070e423b49e1c7e80     [Tue Dec 01 15:55:27.275425 2026] [core:notice] [pid 26519:tid 26519] AH00094: Command line: '/usr/sbin/httpd -D FOREGROUND'
    ...

**4. Larmkedjan (larmtest.sh):**
    Sätter novatrix-cpu-hog i ALARM (test av larmkedjan)
    Kolla din e-post och skräppost!
    Väntar på att larmet går tillbaka till OK...
    Tillstånd: ALARM
    Tillstånd: OK

**5. Skärmdumpar:**
![alt text](<Skärmbild 2026-12-01 170847-1.png>)
![alt text](<Skärmbild 2026-12-01 171023-1.png>)

Koden för `natverk.yaml`, `data.yaml`, `webb.yaml`, `skala.yaml`, `overvakning.yaml`, `deploy-all.sh`, `verify-v48.sh`, `loggar.sh`, `larmtest.sh` och `teardown-v48.sh` finns i repot.

## Kända begränsningar

- SNS-prenumerationen måste bekräftas via länken i mailet, och det måste göras om efter varje ny deploy.
- Det tar några minuter efter start innan en ny server visar minne och disk.
- Sajtkollen räknar tystnad som fel, så larmet kan gå en gång direkt efter en deploy innan första mätningen kommit.
- Larmen går bara till e-post. I en riktig drift hade man behövt någon som är på jouren.
- `lasttest.sh` och `failover-test.sh` använder `date -d` och är testade i Git Bash, inte på macOS.
