# Many senders, one receiver. Close rejects new sends; drain accepted messages before leaving.
Mailbox(msg) :: U64.{
	new! : () => Mailbox(msg)
	close! : Mailbox(msg) => {}

	# Return rejected boxes to Roc: only the sender knows how to release their contents.
	send_boxed! : Mailbox(msg), Box(msg) => Try({}, Box(msg))
	send! : Mailbox(msg), msg => Try({}, [Closed])
	send! = |inbox, message| Mailbox.send_boxed!(inbox, Box.box(message)).map_err(|_| Closed)

	receive_boxed! : Mailbox(msg) => Try(Box(msg), [Closed])
	receive! : Mailbox(msg) => Try(msg, [Closed])
	receive! = |inbox| Mailbox.receive_boxed!(inbox).map_ok(|box| box.unbox())
}
