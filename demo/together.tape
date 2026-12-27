# Run demo/blocks.sh together, which starts an isolated Rex server first.
Output demo/together.gif
Set Shell bash
Set FontSize 16
Set Width 880
Set Height 760
Set Padding 20
Set Theme "Catppuccin Mocha"

Hide
Type "(rex send-key -b chat end; sleep 6; for k in down down down; do rex send-key -b review $k; sleep .3; done; sleep .5; rex send-key -b review c; type-into review 'Could two requests get past this?'; sleep .4; rex send-key -b review enter; sleep 1.2; rex send-key -b review a; sleep 2; rex send-key -b chat enter) & clear" Enter
Sleep 300ms
Type "watch-blocks 24 review 10 chat 24" Enter
Sleep 3s
Show
Sleep 19s
