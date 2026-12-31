# Many senders, one receiver. Close rejects new sends; drain accepted messages before leaving.
Mailbox(msg) :: U64.{
	new! : () => Mailbox(msg)
	close! : Mailbox(msg) => {}

	# Coalesce notifications into one Wake, ahead of queued messages in next!.
	notify! : Mailbox(msg) => {}
	next_boxed! : Mailbox(msg) => [Wake, Message(Box(msg)), Closed]
	next! : Mailbox(msg) => [Wake, Message(msg), Closed]
	next! = |inbox| match inbox.next_boxed!() {
		Wake => Wake
		Message(box) => Message(box.unbox())
		Closed => Closed
	}

	# Return rejected boxes to Roc: only the sender knows how to release their contents.
	send_boxed! : Mailbox(msg), Box(msg) => Try({}, Box(msg))
	send! : Mailbox(msg), msg => Try({}, [Closed])
	send! = |inbox, message| Mailbox.send_boxed!(inbox, Box.box(message)).map_err(|_| Closed)

	receive_boxed! : Mailbox(msg) => Try(Box(msg), [Closed])
	receive! : Mailbox(msg) => Try(msg, [Closed])
	receive! = |inbox| Mailbox.receive_boxed!(inbox).map_ok(|box| box.unbox())
}
