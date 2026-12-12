## 2.10.10 — VPN Director, amtm en automatisch menuherstel

- Alle apparaten blijven zichtbaar bij de standaardinstelling. De Catcher slaat bij het leren van IP-adressen verkeer over dat onder VPN Director valt. Regels met zowel een bron als een bestemming gelden alleen voor die combinatie. Verkeer van volledig gerouteerde apparaten telt niet meer mee voor de bytedrempel.
- De bestaande statustaak controleert elke minuut de Merlin-tab en herstelt een ontbrekende pagina zodra het Addons-menu beschikbaar is.
- De registratie herkent de acht persoonlijke scriptplaatsen in amtm 7.4 en ondersteunt oudere menu's met vier plaatsen.
- De uiteindelijke route bij een gedeeld server-IP hangt af van de volgorde van de routerregels. Controleer die op het apparaat.

## English

- Keep all devices visible. Match source and destination together for VPN Director learning exclusions and omit directed traffic from promotion byte counts.
- Recover a missing Merlin tab or page during the existing minute job. Detect four or eight personal script slots in amtm.
- Verify actual policy order on the router when clients share a server IP.
