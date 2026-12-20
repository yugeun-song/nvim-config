-- Callbacks written as a sequence, and long work in parts that leave the editor free in between.
local M = {}

-- So long one part may hold the editor, which redraws in less than twice that time at 60 Hz.
local PART_NS = 8 * 1e6

---@alias await fun(ask: fun(done: fun(...: any))): ...: any

-- Runs body(await) as a coroutine: await(ask) hands ask a callback and comes back with what it is called with.
-- failed(message) hears of an error in body itself.
---@param body fun(await: await)
---@param failed fun(message: string)
function M.run(body, failed)
  local co

  local function await(ask)
    local answered, waiting, values, count = false, false, {}, 0

    ask(function(...)
      -- A second answer would be taken for that of a later question.
      if answered then
        return
      end

      values, count, answered = { ... }, select("#", ...), true
      if waiting then
        coroutine.resume(co)
      end
    end)

    if not answered then
      waiting = true
      coroutine.yield()
    end

    return unpack(values, 1, count)
  end

  co = coroutine.create(function()
    local ok, err = xpcall(body, debug.traceback, await)

    if not ok then
      failed(tostring(err))
    end
  end)

  coroutine.resume(co)
end

-- done(answers): what ask(item, answered) answers for each item, in the order of the items, all asked at once.
---@generic T
---@param items T[]
---@param ask fun(item: T, answered: fun(answer: any))
---@param done fun(answers: table<integer, any>)
function M.gather(items, ask, done)
  local answers, left = {}, #items

  if left == 0 then
    return done(answers)
  end

  for i, item in ipairs(items) do
    ask(item, function(answer)
      answers[i], left = answer, left - 1
      if left == 0 then
        done(answers)
      end
    end)
  end
end

-- A function to call between the parts of a long piece of work: once they took PART_NS it lets the editor take input.
---@param await await
---@return fun()
function M.pacer(await)
  local since = vim.uv.hrtime()

  return function()
    if vim.uv.hrtime() - since < PART_NS then
      return
    end

    await(function(done)
      vim.defer_fn(done, 1)
    end)

    since = vim.uv.hrtime()
  end
end

-- A question that is asked once, however often its answer is wanted.
---@param ask fun(done: fun(answer: any))
---@return fun(done: fun(answer: any))
function M.once(ask)
  local waiting, is_answered, answer

  return function(done)
    if is_answered then
      return done(answer)
    elseif waiting then
      waiting[#waiting + 1] = done

      return
    end

    waiting = { done }
    ask(function(given)
      answer, is_answered = given, true
      for _, waiter in ipairs(waiting) do
        waiter(answer)
      end
    end)
  end
end

return M
