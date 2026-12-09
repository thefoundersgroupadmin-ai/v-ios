#!/usr/bin/env python3
"""Full-screen desk panel: PhoneBox's options toolbar (a grey bar above the panel) becomes an
invisible tap target in the top-right corner over a full-screen panel. Fails loudly if the pinned
PhoneBox source no longer matches."""
import sys

p = sys.argv[1] + "/ios/PhoneBox/PhoneBox/RootView.swift"
s = open(p).read()
edits = [
    ("        VStack(spacing: 0) {\n            HStack {\n                Spacer(minLength: 0)",
     "        ZStack(alignment: .topTrailing) {\n            HStack {\n                Spacer(minLength: 0)"),
    ("            .padding(.horizontal, 4)\n            .background(.bar)\n",
     "            .padding(.horizontal, 4)\n            .opacity(0.02) // invisible, still tappable: options live in the top-right corner\n            .zIndex(1)\n"),
]
for old, new in edits:
    if s.count(old) != 1:
        sys.exit("patch-phonebox: source changed, update the patch: " + old[:60])
    s = s.replace(old, new)
open(p, "w").write(s)
print("patched", p)
