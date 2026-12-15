app [main!] { pf: platform "main.roc" }

import pf.Mailbox
import pf.Stderr
import pf.Task

Request : { items : List(Str), reply : Mailbox(Try(Str, Str)) }

prefix = "a heap-allocated message sent across tasks: "

main! : List(Str) => I32
main! = |_args| {
	inbox : Mailbox(Request)
	inbox = Mailbox.new!()
	reply : Mailbox(Try(Str, Str))
	reply = Mailbox.new!()
	match Task.run!(
		|| {
			var $i = 0.U64
			while $i < 200 {
				match inbox.send!({ items: [prefix.concat($i.to_str())], reply }) {
					Ok({}) => {}
					Err(Closed) => crash "send rejected before close"
				}
				$i = $i + 1
			}
			if reply.receive!() != Ok(Ok(prefix.concat("199"))) {
				crash "incorrect receipt"
			}
			inbox.close!()
		},
	) {
		Err(_) => crash "could not start mailbox task"
		Ok({}) => {}
	}
	var $count = 0.U64
	while True {
		match inbox.receive!() {
			Err(Closed) => break
			Ok({ items, reply: target }) => {
				if items != [prefix.concat($count.to_str())] {
					crash "out of order"
				}
				$count = $count + 1
				if $count == 200 {
					_ = target.send!(Ok(Str.join_with(items, "")))
				}
			}
		}
	}
	if $count != 200 {
		crash "lost messages"
	}
	_ = reply.send!(Err(prefix.concat("failure")))
	reply.close!()
	if reply.send!(Ok(prefix.concat("late"))) != Err(Closed) {
		crash "accepted after close"
	}
	if reply.receive!() != Ok(Err(prefix.concat("failure"))) {
		crash "lost buffered message on close"
	}
	if reply.receive!() != Err(Closed) {
		crash "expected end of mailbox"
	}
	Stderr.line!("Mailbox: ordered sends, typed receipt and close/drain passed")
	0
}
