return {
  {
    "sachchidanandx/pi.nvim",
    cmd = { "PiLink", "PiAdd", "PiSend", "PiPrompt", "PiStatus", "PiStop" },
    opts = {
      -- You run pi in a separate tmux pane; nvim links to it over a Unix socket.
      send_behavior = "context", -- "context" (no turn) or "prompt" (triggers a turn)
      selection = {
        track = false, -- set true to push live cursor/selection to pi
        debounce_ms = 150,
      },
    },
    keys = {
      { "<leader>a", "", desc = "+ai", mode = { "n", "v" } },
      { "<leader>al", "<cmd>PiLink<cr>", desc = "Link to a pi session" },
      { "<leader>ac", "<cmd>PiStatus<cr>", desc = "pi Status" },
      { "<leader>ab", "<cmd>PiAdd %<cr>", desc = "Add current buffer to pi" },
      { "<leader>as", "<cmd>PiSend<cr>", mode = "v", desc = "Send selection to pi" },
      { "<leader>ap", "<cmd>PiPrompt<cr>", mode = "v", desc = "Prompt pi with selection" },
      -- Add the file under the cursor in a snacks.explorer picker
      {
        "<leader>as",
        function()
          if not Snacks then
            return
          end
          local pickers = Snacks.picker.get({ source = "explorer" })
          local item = pickers[1] and pickers[1].list:current()
          if item and item.file then
            vim.cmd("PiAdd " .. vim.fn.fnameescape(item.file))
          end
        end,
        desc = "Add file to pi",
        ft = "snacks_picker_list",
      },
    },
  },
}
