#!/bin/sh
# Kitty graphics check for Fugue. Run it in a Fugue terminal: sh examples/inline-images.sh
# Needs nothing beyond sh, printf and base64. It shows, from top to bottom:
#   1. a PNG sent inline (f=100), decoded by the terminal;
#   2. the same PNG read from a file path (t=f) and from a temporary file (t=t) that the
#      terminal deletes after reading;
#   3. a four-frame animation that loops until you clear the screen;
#   4. a strip drawn under a line of text (z<0);
#   5. the PNG again as an iTerm2 inline image, the sequence imgcat sends.
# If only the captions appear, the terminal ignored the images.
set -eu

BADGE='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'
FRAME1='/8QA///EAP//xAD//8QA/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa///EAP//xAD//8QA///EAP8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv//xAD//8QA///EAP//xAD/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr//8QA///EAP//xAD//8QA/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/w=='
FRAME2='KDxa/yg8Wv8oPFr/KDxa///EAP//xAD//8QA///EAP8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv//xAD//8QA///EAP//xAD/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr//8QA///EAP//xAD//8QA/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa///EAP//xAD//8QA///EAP8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/w=='
FRAME3='KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv//xAD//8QA///EAP//xAD/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr//8QA///EAP//xAD//8QA/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa///EAP//xAD//8QA///EAP8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv//xAD//8QA///EAP//xAD/KDxa/yg8Wv8oPFr/KDxa/w=='
FRAME4='KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr//8QA///EAP//xAD//8QA/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa///EAP//xAD//8QA///EAP8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv//xAD//8QA///EAP//xAD/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr/KDxa/yg8Wv8oPFr//8QA///EAP//xAD//8QA/w=='

# One Kitty graphics command. q=2 keeps the terminal from answering.
apc() { printf '\033_G%s\033\\' "$1"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

printf '\033[1mKitty graphics in Fugue\033[0m\n\n'

printf '1. PNG sent inline\n'
apc "a=T,f=100,c=12,r=6,i=4201,q=2;$BADGE"
printf '\n\n'

file=$(mktemp /tmp/fugue-inline-images-XXXXXX)
temp=$(mktemp /tmp/tty-graphics-protocol-XXXXXX)
trap 'rm -f "$file" "$temp"' EXIT
printf '%s' "$BADGE" | base64 --decode > "$file"
cp "$file" "$temp"
printf '2. PNG read from a file, then from a temporary file\n'
apc "a=T,t=f,f=100,c=6,r=3,i=4202,q=2;$(b64 "$file")"
printf '  '
apc "a=T,t=t,f=100,c=6,r=3,i=4203,q=2;$(b64 "$temp")"
printf '\n\n'

printf '3. Animation (4 frames, 150 ms each, loops)\n'
apc "a=T,f=32,s=16,v=4,c=16,r=2,i=4204,q=2;$FRAME1"
apc "a=f,f=32,s=16,v=4,i=4204,z=150,q=2;$FRAME2"
apc "a=f,f=32,s=16,v=4,i=4204,z=150,q=2;$FRAME3"
apc "a=f,f=32,s=16,v=4,i=4204,z=150,q=2;$FRAME4"
apc "a=a,i=4204,r=1,z=150,q=2"   # the first frame starts without a gap; give it one
apc "a=a,i=4204,s=3,v=1,q=2"     # play, looping forever
printf '\n\n'

printf '4. Image under text (z<0)\n'
apc "a=T,f=24,s=1,v=1,c=44,r=1,i=4205,z=-1,C=1,q=2;AICA"
printf '\033[1;38;2;255;255;255m  this line is drawn over a teal image strip\033[0m\n\n'

printf '5. iTerm2 inline image (OSC 1337 File=)\n'
printf '\033]1337;File=inline=1;width=12:%s\a' "$BADGE"
printf '\n\n'

if [ -e "$temp" ]; then
    printf 'Note: the terminal did not take the temporary file (it is still there).\n'
fi
