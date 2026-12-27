#!/bin/sh
# Name: Exia
# Author: Project Exia
# Icon:
# DontUseFBInk
# Opens Exia from the Kindle's library: starts KOReader, which opens Exia's home. No KUAL needed.
# Exia for Kindle copies this file into the Kindle's documents folder so it shows up in the library.
KOREADER=/mnt/us/koreader/koreader.sh
[ -x "$KOREADER" ] || exit 1
# KOReader already running: never start a second one.
if pidof reader.lua >/dev/null 2>&1; then exit 0; fi
if command -v setsid >/dev/null 2>&1; then
    setsid "$KOREADER" --kual >/dev/null 2>&1 &
else
    nohup "$KOREADER" --kual >/dev/null 2>&1 &
fi
exit 0
