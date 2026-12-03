app [main!] { pf: platform "../platform/main.roc" }

import pf.Http
import pf.HttpServer
import pf.Stdout
import pf.Task

send! = |base, id| {
	request = { method: "POST", url: "${base}/${id}", headers: [], body: id.to_utf8(), timeout_ms: 10000 }
	match Http.send!(request) {
		Ok(reply) if reply.status == 200 and reply.body == id.to_utf8() => Stdout.line!("ok ${id}")
		Ok(_) => Stdout.line!("bad-reply ${id}")
		Err(e) => Stdout.line!("${e} ${id}")
	}
}

burst! = |base, ids| {
	for id in ids {
		Task.run!(
			Box.box(
				|| {
					if id.starts_with("nested") {
						Task.sleep!(1)
						Task.run!(Box.box(|| send!(base, id)))
					} else {
						send!(base, id)
					}
				},
			),
		)
	}
	0
}

main! = |args| match args {
	["listen", address, base, .. as ids] => {
		server = HttpServer.create().get("/probe", |_| HttpServer.text("foreground"))
		match server.serve!(address) {
			Ok({}) => burst!(base, ids)
			Err(_) => 1
		}
	}
	[base, .. as ids] => burst!(base, ids)
	_ => 2
}
