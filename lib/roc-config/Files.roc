Files :: { files : Dict(Str, Str), issues : List(Files.Issue) }.{
	Issue : [Error(Str), Warning(Str)]
	Severity : [Error, Warning]

	issue : Severity, Str -> Issue
	issue = |severity, message| match severity {
		Error => Error(message)
		Warning => Warning(message)
	}

	empty : () -> Files
	empty = || Files.{ files: Dict.empty(), issues: [] }

	contents : Files -> Dict(Str, Str)
	contents = |Files.{ files, issues: _ }| files

	issues : Files -> List(Issue)
	issues = |Files.{ files: _, issues: found }| found

	report : Files, List(Issue) -> Files
	report = |Files.{ files, issues: found }, more| Files.{ files, issues: found.concat(more) }

	add : Files, Str, Str -> Files
	add = |Files.{ files, issues: found }, path, content| {
		if path.to_utf8().contains(0) or path.split_on("/").any(|part| part.is_empty() or part == "." or part == "..") {
			Files.{ files, issues: found.append(Error("Invalid output path: ${path}")) }
		} else if files.contains(path) {
			Files.{ files, issues: found.append(Error("Duplicate file: ${path}")) }
		} else {
			Files.{ files: files.insert(path, content), issues: found }
		}
	}

	merge : Files, Files -> Files
	merge = |self, other| other.contents().fold(self.report(other.issues()), add)

	dir : Files, Str -> Files
	dir = |self, prefix| self.contents().fold(empty().report(self.issues()), |acc, path, content| acc.add("${prefix}/${path}", content))
}

expect {
	first = Files.empty().add("ci.yml", "first").dir("workflows")
	second = Files.empty().add("workflows/ci.yml", "second").report([Warning("review")])
	result = first.merge(second)
	result.contents() == Dict.single("workflows/ci.yml", "first") and result.issues() == [Warning("review"), Error("Duplicate file: workflows/ci.yml")]
}

expect ["", "/absolute", "a/../b", "./b", "a//b", "a/"].all(
	|path| {
		result = Files.empty().add(path, "content")
		result.contents().is_empty() and result.issues() == [Error("Invalid output path: ${path}")]
	},
)
