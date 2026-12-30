#!/usr/bin/env python3
"""The changes PodMouse makes to the files it takes from AirPointer (MIT).

Run once on fresh copies. Each replacement must match exactly once, so an
upstream change is noticed instead of silently skipped.
"""
from pathlib import Path

here = Path(__file__).parent / "AirPointer"


def change(name, pairs):
    path = here / name
    text = path.read_text()
    for old, new in pairs:
        assert text.count(old) == 1, f"{name}: {text.count(old)} matches for {old[:60]!r}"
        text = text.replace(old, new)
    path.write_text(text)


# 1. The helper also reports the battery packet (AACP opcode 0x04) in status.json.
#    It only reads what the AirPods already send; nothing new is written to them.
change("CaseSustainedRenewal.m", [
    ("@property NSMutableArray *earbudStateEvents;\n",
     "@property NSMutableArray *earbudStateEvents;\n@property NSArray *battery; // PodMouse: [component, level, status] rows\n"),
    ("            } else if (opcode == 0x17) {\n",
     "            } else if (opcode == 0x04) {\n"
     "                // PodMouse: battery rows, [component 1 level status 1] each. 2 right, 4 left, 8 case.\n"
     "                if(i+7>count) break;\n"
     "                NSUInteger rows=b[i+6];\n"
     "                if(rows>8) {self.controls++;self.scanned+=6;continue;}\n"
     "                if(i+7+rows*5>count) break;\n"
     "                NSMutableArray *battery=NSMutableArray.array;\n"
     "                for(NSUInteger k=0;k<rows;k++) {const uint8_t *r=b+i+7+k*5;[battery addObject:@[@(r[0]),@(r[2]),@(r[3])]];}\n"
     "                self.battery=battery;self.controls++;self.scanned+=7+rows*5;\n"
     "            } else if (opcode == 0x17) {\n"),
    ('@"sensors":sensors,@"earbud_state_events":[reader.earbudStateEvents copy],',
     '@"sensors":sensors,@"battery":reader.battery?:@[],@"earbud_state_events":[reader.earbudStateEvents copy],'),
])

# 2. PodMouse also uses the Core Audio wrapper to pick the AirPods for sound.
change("AudioOutputGuard.swift", [
    ("private enum PointerAudioHardware{", "enum PointerAudioHardware{"),
])

# 3. Its own data folder and name in what people read.
for name in ("ClosedCaseAirPods.swift", "AudioOutputGuard.swift"):
    path = here / name
    path.write_text(path.read_text().replace("AirPointer", "PodMouse"))

print("changes applied")
