# Run demo/agents.sh, which starts an isolated Rex server with made-up agents first.
Output demo/agents.gif
Set Shell bash
Set FontSize 18
Set Width 1000
Set Height 420
Set Padding 24
Set Theme "Catppuccin Mocha"

Hide
Type "(sleep 4; rex send --submit -s api ask; sleep 4; rex send-key -b agents down; sleep 1; rex send-key -b agents down; sleep 1.6; rex send-key -b agents r; sleep .7; type-into agents 'Add a free plan too'; sleep .6; rex send-key -b agents enter) & clear" Enter
Sleep 300ms
Type "watch-block agents 20 16" Enter
Sleep 1500ms
Show
Sleep 15s
