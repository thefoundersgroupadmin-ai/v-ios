#!/usr/bin/env python3
"""Full-screen desk panel: PhoneBox's options toolbar (a grey bar above the panel) is removed; the
options open with a long press on the top-right corner, over a full-screen panel. Fails loudly if
the pinned PhoneBox source no longer matches."""
import sys

p = sys.argv[1] + "/ios/PhoneBox/PhoneBox/RootView.swift"
s = open(p).read()
old = '''        VStack(spacing: 0) {
            HStack {
                Spacer(minLength: 0)
                Button {
                    showingOptions = true
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 19))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Paired computers")
            }
            .padding(.horizontal, 4)
            .background(.bar)
'''
new = '''        ZStack(alignment: .topTrailing) {
            // V: no toolbar; a long press on the top-right corner opens the options.
            Color.clear
                .frame(width: 80, height: 80)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.8) { showingOptions = true }
                .accessibilityLabel("Paired computers")
                .accessibilityAddTraits(.isButton)
                .zIndex(1)
'''
if s.count(old) != 1 or "ellipsis.circle" in s.replace(old, ""):
    sys.exit("patch-phonebox: source changed, update the patch")
s = s.replace(old, new)
assert ".background(.bar)" not in s and "ellipsis.circle" not in s
open(p, "w").write(s)
print("patched", p, "(toolbar removed)")
