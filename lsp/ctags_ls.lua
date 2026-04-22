local M = {}

M.cmd = function(dispatchers) return require('ctags_ls.server').cmd(dispatchers) end

M.filetypes = { 'c', 'cpp', 'go', 'lua', 'python', 'javascript', 'rust', 'ruby', 'java', 'sh' }
M.root_markers = { 'tags', '.git' }

return M
