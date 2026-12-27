# Run demo/blocks.sh review, which starts an isolated Rex server first.
Output demo/review.gif
Set Shell bash
Set FontSize 18
Set Width 980
Set Height 640
Set Padding 24
Set Theme "Catppuccin Mocha"

Hide
Type "(rex send-key -b review end; sleep 7; for k in down down down down down down down c; do rex send-key -b review $k; sleep .15; done; type-into review 'Does this overflow?'; rex send-key -b review enter; sleep 1; rex send-key -b review s; sleep 2; rex send-key -b review u; sleep 1; rex send-key -b review y) & clear" Enter
Sleep 300ms
Type "watch-block review 17 24" Enter
Sleep 700ms
Show
Sleep 15s
