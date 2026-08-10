return {
  {
    "sachchidanandx/pi.nvim",
    -- for local development:
    -- dir = "~/sachchidanandx/pi.nvim",
    -- dev = true,
    cmd = {
      "PiToggle", "PiResume", "PiNew", "PiRestart",
      "PiAdd", "PiSend", "PiPrompt", "PiStatus",
    },
    opts = {
      -- Each nvim instance owns one embedded pi session (1:1).
      position = "float", -- "float" | "left" | "right" | "bottom" | "buffer"
      -- float = { width = 0.85, height = 0.85, border = "rounded", title = " pi " },
      -- split_size = 0.35,
      -- pi_args = {},
      focus_on_send = true, -- enter the pi terminal after sending context
      selection = {
        track = false, -- set true to push live cursor/selection to pi
        debounce_ms = 150,
      },
    },
    keys = {
      { "<leader>a", "", desc = "+ai", mode = { "n", "v" } },
      { "<leader>ac", "<cmd>PiResume<cr>", desc = "pi: resume last session" },
      { "<leader>an", "<cmd>PiNew<cr>", desc = "pi: new session" },
      {
        "<leader>as",
        function()
          require("pinvim").send()
        end,
        mode = { "n", "v" },
        desc = "pi: send selection / buffer",
      },
      { "<leader>ao", "<cmd>PiToggle<cr>", desc = "pi: toggle terminal" },
      { "<leader>ap", "<cmd>PiSend!<cr>", mode = "v", desc = "pi: prompt with selection (immediate turn)" },
      -- Send the file under the cursor in a snacks.explorer picker
      {
        "<leader>as",
        function()
          if not Snacks then
            return
          end
          local pickers = Snacks.picker.get({ source = "explorer" })
          local item = pickers[1] and pickers[1].list:current()
          if item and item.file then
            require("pinvim").add(item.file)
          end
        end,
        desc = "pi: send file",
        ft = "snacks_picker_list",
      },
    },
  },
}
