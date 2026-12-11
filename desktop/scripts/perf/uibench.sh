#!/bin/bash
# uibench.sh <app> <profile> : scripted UI interactions with the frame-hitch meter around each.
app=$1; prof=$2; shift 2
U='http://[::1]:4191'   # run under withservers.sh
script=$(cat <<SCRIPT
wait 2
open $U/simple.html
wait 1.2
open $U/adtest.html
wait 1.2
open $U/heavy.html
wait 2.5
hitch start
wait 3
hitch stop idle
hitch start
select 0
wait 0.35
select 1
wait 0.35
select 2
wait 0.35
select 0
wait 0.35
select 1
wait 0.35
select 2
wait 0.35
select 0
wait 0.35
select 2
wait 0.35
hitch stop tabswitch
hitch start
swipeanim 1 0.45
wait 0.7
swipeanim -1 0.45
wait 0.7
swipeanim 1 0.45
wait 0.7
swipeanim -1 0.45
wait 0.7
hitch stop swipe
hitch start
sidebar
wait 0.6
sidebar
wait 0.6
sidebar
wait 0.6
sidebar
wait 0.6
hitch stop sidebar
cmdbar
wait 0.6
hitch start
type a
wait 0.12
type l
wait 0.12
type p
wait 0.12
type h
wait 0.12
type a
wait 0.12
type 1
wait 0.12
type 2
wait 0.12
key backspace
wait 0.12
key backspace
wait 0.12
key backspace
wait 0.4
hitch stop typing
cmdbar close
wait 0.5
hitch start
open $U/simple.html
wait 1.0
close
wait 0.5
open $U/simple.html
wait 1.0
close
wait 0.5
open $U/simple.html
wait 1.0
close
wait 0.5
hitch stop newtab
hitch start
resize 1000 700
wait 0.7
resize 1320 860
wait 0.7
resize 1000 700
wait 0.7
resize 1320 860
wait 0.7
hitch stop resize
quit
SCRIPT
)
printf '%s\n' "$script" | python3 "$(dirname "$0")/tuff.py" "$app" "$prof" 120 - "$@" 2>&1 | grep -E 'hitch |TIMEOUT|exit=' | sed -E 's/^ *[0-9]+ +//'
