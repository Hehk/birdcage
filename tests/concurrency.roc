app [main!] { pf: platform "../platform/main.roc" }

import pf.Host
import pf.Http
import pf.Stdout
import pf.Task

send! = |url| {
	match Http.send!({ method: "POST", url, body: [0, 255], headers: [{ name: "X-Test", value: "overlap" }], timeout_ms: 3000 }) {
		Ok(response) if response.status == 302 and response.body == [255, 0] => Stdout.line!("response")
		_ => Host.exit_code!(1)
	}
}

main! = |args| match args {
	["timer"] => {
		Task.run!(
			Box.box(
				|| {
					Task.run!(Box.box(|| Stdout.line!("peer")))
					Task.sleep!(50)
					Stdout.line!("awake")
				},
			),
		)
		0
	}
	[url] => {
		Task.run!(Box.box(|| send!(url)))
		Task.run!(
			Box.box(
				|| {
					Task.sleep!(10)
					Task.run!(Box.box(|| send!(url)))
				},
			),
		)
		0
	}
	_ => 2
}
