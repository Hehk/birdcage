import core.Core
import pf.HttpServer
import pf.Stderr
import server.Feed

Events := [].{
	list! = |storage, query| {
		{ after, limit } = match Feed.pagination(query) {
			Ok(value) => value
			Err(InvalidPage) => return HttpServer.plain(400, "Expected a nonnegative after ID and a limit from 1 to 100")
		}
		match Core.list_events!(storage, after, limit) {
			Ok(page) => HttpServer.json(Feed.encode_page(page))
			Err(detail) => {
				Stderr.line!("Event request failed: ${detail}")
				HttpServer.plain(500, "Event request failed")
			}
		}
	}
}
