#!/bin/bash
# Renders the simulator's six turns with three macOS voices (two Dutch, one English).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p clips
say_clip() { say -v "$1" --file-format=WAVE --data-format=LEI16@22050 -o "clips/$2.wav" "$3"; }
say_clip Xander 01 "Goedemorgen allemaal, fijn dat jullie er zijn. Laten we beginnen met de planning voor het volgende kwartaal en de openstaande actiepunten."
say_clip Ellen 02 "Dank je. Het budgetvoorstel is klaar en ik deel het direct na dit overleg met iedereen. Er zitten nog twee open vragen in over de licenties."
say_clip Daniel 03 "Good morning. From our side the timeline works, we only need the final delivery dates before the end of this week to confirm the team."
say_clip Xander 04 "Prima, dan verplaatsen we de review naar de eerste week van december. Ik stuur vandaag nog een nieuwe uitnodiging rond."
say_clip Ellen 05 "Akkoord. Ik werk het overzicht bij en zorg dat de cijfers voor vrijdag compleet zijn, zodat we ze dinsdag kunnen bespreken."
say_clip Daniel 06 "Thank you everyone. I will send a short summary with the open points this afternoon, and we talk again next Tuesday."
echo "Rendered $(ls clips | wc -l | tr -d ' ') clips."
