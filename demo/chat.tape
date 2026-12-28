# Run demo/blocks.sh chat, which starts an isolated Rex server first.
Output demo/chat.gif
Set Shell bash
Set FontSize 18
Set Width 980
Set Height 640
Set Padding 24
Set Theme "Catppuccin Mocha"

Hide
Type "(rex send-key -b chat ctrl+r; sleep 1.5; type-into chat 'Can two requests get past the limit? Fix it'; sleep .5; rex send-key -b chat enter; sleep 5; rex send-key -b chat ctrl+y) & clear" Enter
Sleep 300ms
Type "watch-block chat 17 24" Enter
Sleep 700ms
Show
Sleep 13s
