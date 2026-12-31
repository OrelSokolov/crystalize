# Examples project

A four-file Ruby project used as the project-mode fixture:
`crystalize examples_project out-project` converts the whole tree,
rewrites requires and runs one shared type-inference pass over all
files (call sites in app.rb type parameters in lib/*.rb).

The check: `ruby examples_project/app.rb` and
`crystal run out-project/app.cr` must print identical stdout.
