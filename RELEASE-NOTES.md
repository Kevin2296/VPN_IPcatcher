## 2.10.11 — Route per verbinding

- Live verkeer toont per TCP- of UDP-verbinding de geschatte route en interface naast de lijststatus. Filter op WAN, VPN of onbekend.
- De schatting vergelijkt het NAT-retouradres met lokale IPv4-adressen. Bij een gedeeld VPN-adres blijft de specifieke tunnel onbekend.
- De 30 grootste verbindingen worden afzonderlijk getoond, inclusief bronpoort. Detectie, VPN Director en routering blijven ongewijzigd.

## English

Live traffic shows the top 30 individual connections, their source ports and inferred WAN/VPN paths separately from list status. Filter by WAN, VPN or unknown. Shared VPN addresses do not identify a specific tunnel. Routing and detection are unchanged.
