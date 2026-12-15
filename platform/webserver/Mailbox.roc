# Many senders, one receiver. Close rejects new casts; drain accepted messages before leaving.
Mailbox(msg) :: U64.{
	new! : () => Mailbox(msg)
	close! : Mailbox(msg) => {}

	# Return rejected boxes to Roc: only the sender knows how to release their contents.
	cast_boxed! : Mailbox(msg), Box(msg) => Try({}, Box(msg))
	cast! : Mailbox(msg), msg => Try({}, [Closed])
	cast! = |inbox, message| Mailbox.cast_boxed!(inbox, Box.box(message)).map_err(|_| Closed)

	receive_boxed! : Mailbox(msg) => Try(Box(msg), [Closed])
	receive! : Mailbox(msg) => Try(msg, [Closed])
	receive! = |inbox| Mailbox.receive_boxed!(inbox).map_ok(|box| box.unbox())
}
