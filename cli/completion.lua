local words =
  "project status doctor scope include exclude files grep database compile-info lsp config state cache completion version help"
return function(shell)
  if shell == "bash" then
    return "complete -W '" .. words .. "' scoper"
  elseif shell == "zsh" then
    return "#compdef scoper\n_arguments '1:command:(" .. words .. ")'"
  elseif shell == "fish" then
    return "complete -c scoper -f -a '" .. words .. "'"
  elseif shell == "powershell" then
    return "Register-ArgumentCompleter -Native -CommandName scoper -ScriptBlock { param($wordToComplete) '"
      .. words
      .. "' -split ' ' | Where-Object { $_ -like \"$wordToComplete*\" } }"
  end
  require("cli.protocol").fail("unsupported shell")
end
