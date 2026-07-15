return {
  {
    "sachchidanandx/pi.nvim",
    cmd = { "PiStart", "PiAdd", "PiSend", "PiPrompt", "PiStatus", "PiSelect", "PiStop" },
    opts = {
      -- You run pi in a separate tmux pane; nvim just links to it.
      send_behavior = "context", -- "context" (no turn) or "prompt" (triggers a turn)
      auto_start_server = true,  -- start nvim callback server so pi tools can query nvim
      auto_select = "cwd",       -- auto-link the pi session whose cwd matches nvim's
      selection = {
        track = false,           -- set true to push live cursor/selection to pi
        debounce_ms = 150,
      },
    },
    keys = {
      { "<leader>a", "", desc = "+ai", mode = { "n", "v" } },
      { "<leader>ac", "<cmd>PiStatus<cr>", desc = "pi Status" },
      { "<leader>ab", "<cmd>PiAdd %<cr>", desc = "Add current buffer to pi" },
      { "<leader>as", "<cmd>PiSend<cr>", mode = "v", desc = "Send selection to pi" },
      { "<leader>ap", "<cmd>PiPrompt<cr>", mode = "v", desc = "Prompt pi with selection" },
      { "<leader>aP", "<cmd>PiSelect<cr>", desc = "Select pi session" },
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
