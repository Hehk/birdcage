import Value

Diagnostic : [At(Str, Config.Issue), Conflict(Str, Str)]

Config :: { files : Dict(Str, Str), diagnostics : List(Diagnostic) }.{
	Document : { value : Value, issues : List(Issue) }
	Issue : [Error(Str), Warning(Str)]
	Severity : [Error, Warning]

	issue : Severity, Str -> Issue
	issue = |severity, message| match severity {
		Error => Error(message)
		Warning => Warning(message)
	}

	File :: { body : Str, diagnostics : List(Issue) }.{
		content : File -> Str
		content = |file| file.body

		issues : File -> List(Issue)
		issues = |file| file.diagnostics

		report : File, List(Issue) -> File
		report = |file, more| File.{ body: file.body, diagnostics: file.diagnostics.concat(more) }

		prepend : File, Str -> File
		prepend = |file, prefix| File.{ body: "${prefix}${file.body}", diagnostics: file.diagnostics }
	}

	text : Str -> File
	text = |body| File.{ body, diagnostics: [] }

	empty : () -> Config
	empty = || Config.{ files: Dict.empty(), diagnostics: [] }

	contents : Config -> Dict(Str, Str)
	contents = |self| self.files

	issues : Config -> List(Issue)
	issues = |self| self.diagnostics.map(
		|problem| match problem {
			At(path, Error(message)) => Error("${path}: ${message}")
			At(path, Warning(message)) => Warning("${path}: ${message}")
			Conflict(path, other) => Error("${path}: file/directory conflict with ${other}")
		},
	)

	add : Config, Str, File -> Config
	add = |self, path, file| {
		found = file.issues().map(|problem| At(path, problem))
		insert(Config.{ files: self.files, diagnostics: self.diagnostics.concat(found) }, path, file.content())
	}

	add_dir : Config, Str, Config -> Config
	add_dir = |parent, prefix, child| {
		if !valid_path(prefix) {
			found = parent.diagnostics.concat(child.diagnostics).append(At(prefix, Error("invalid directory path")))
			return Config.{ files: parent.files, diagnostics: found }
		}
		place(parent, "${prefix}/", child)
	}

	merge : Config, Config -> Config
	merge = |parent, child| place(parent, "", child)
}

valid_path : Str -> Bool
valid_path = |path| !path.to_utf8().contains(0) and path.split_on("/").all(|part| !part.is_empty() and part != "." and part != "..")

insert : Config, Str, Str -> Config
insert = |Config.{ files, diagnostics }, path, content| {
	if !valid_path(path) {
		return Config.{ files, diagnostics: diagnostics.append(At(path, Error("invalid output path"))) }
	}
	if files.contains(path) {
		return Config.{ files, diagnostics: diagnostics.append(At(path, Error("duplicate file"))) }
	}
	match files.keys().find_first(|other| path.starts_with("${other}/") or other.starts_with("${path}/")) {
		Ok(other) => Config.{ files, diagnostics: diagnostics.append(Conflict(path, other)) }
		Err(_) => Config.{ files: files.insert(path, content), diagnostics }
	}
}

place : Config, Str, Config -> Config
place = |parent, prefix, child| {
	scoped = child.diagnostics.map(
		|problem| match problem {
			At(path, issue) => At("${prefix}${path}", issue)
			Conflict(path, other) => Conflict("${prefix}${path}", "${prefix}${other}")
		},
	)
	combined = Config.{ files: parent.files, diagnostics: parent.diagnostics.concat(scoped) }
	child.files.fold(combined, |out, path, content| insert(out, "${prefix}${path}", content))
}

expect {
	file = Config.text("ci").report([Warning("review")]).prepend("# generated\n")
	child = Config.empty().add("ci.yml", file)
	github = Config.empty().add_dir("workflows", child)
	result = Config.empty().add("NOTICE", Config.text("docs")).add_dir(".github", github).add_dir("copy", child)
	result.contents() == Dict.from_list([("NOTICE", "docs"), (".github/workflows/ci.yml", "# generated\nci"), ("copy/ci.yml", "# generated\nci")]) and
		result.issues() == [Warning(".github/workflows/ci.yml: review"), Warning("copy/ci.yml: review")]
}

expect {
	first = Config.empty().add("ci.yml", Config.text("first"))
	second = Config.empty().add("ci.yml", Config.text("second").report([Error("invalid workflow")]))
	result = Config.empty().add_dir("workflows", first.merge(second))
	result.contents() == Dict.single("workflows/ci.yml", "first") and
		result.issues() == [Error("workflows/ci.yml: invalid workflow"), Error("workflows/ci.yml: duplicate file")]
}

expect {
	child = Config.empty().add("x", Config.text("child"))
	result = Config.empty().add("a/x", Config.text("parent")).add_dir("a", child)
	result.contents() == Dict.single("a/x", "parent") and result.issues() == [Error("a/x: duplicate file")]
}

expect [("a", "a/b"), ("a/b", "a")].all(
	|(first, second)| {
		child = Config.empty().add(first, Config.text("first")).add(second, Config.text("second")).add("ab", Config.text("ok"))
		result = Config.empty().add_dir("docs", child)
		result.contents() == Dict.from_list([("docs/${first}", "first"), ("docs/ab", "ok")]) and
			result.issues() == [Error("docs/${second}: file/directory conflict with docs/${first}")]
	},
)

expect ["", "/absolute", "a/../b", "./b", "a//b", "a/"].all(
	|path| {
		child = Config.empty().add(path, Config.text("content").report([Warning("review")]))
		result = Config.empty().add_dir(path, child)
		result.contents().is_empty() and result.issues() == [Warning("${path}: review"), Error("${path}: invalid output path"), Error("${path}: invalid directory path")]
	},
)
