-- C# snippets. Bodies use LSP snippet syntax ($1, ${1:default}, $0) and tabs
-- for indentation, which vim.snippet converts to the buffer's shiftwidth.
--
-- A body is a string or a function(ctx) returning one; ctx is built below.
-- `type = true` marks a whole-type snippet: the file-scoped namespace goes in
-- front of it when the file doesn't have one yet.

local M = {}

-- Text going into a snippet body literally.
local function escape(text)
	return (text:gsub("[\\$}]", "\\%0"))
end

-- A folder or project name as a namespace segment, the way the SDK does it.
local function identifier(text)
	text = text:gsub("[^%w_]", "_")
	return text:match("^%d") and "_" .. text or text
end

-- Everything in a dotted name, minus empty parts.
local function dotted(text)
	local parts = {}
	for part in text:gmatch("[^.]+") do
		parts[#parts + 1] = identifier(part)
	end
	return table.concat(parts, ".")
end

local function read(path)
	local file = io.open(path, "rb")
	if not file then
		return ""
	end
	local text = file:read("*a")
	file:close()
	return text
end

-- <RootNamespace> if the project sets one, else the project file's name.
local function root_namespace(csproj)
	local project = vim.fn.fnamemodify(csproj, ":t:r")
	local xml = read(csproj):gsub("<!%-%-.-%-%->", "")
	local root = xml:match("<RootNamespace>%s*(.-)%s*</RootNamespace>")
	if root then
		root = root:gsub("%$%(MSBuildProjectName%)", function()
			return project
		end)
	end
	-- Other MSBuild properties can't be evaluated from here.
	if not root or root == "" or root:find("$(", 1, true) then
		root = project
	end
	return dotted(root)
end

-- Namespace for a file: the nearest project's root namespace plus the folders
-- between the project and the file. Without a project, the folder's own name.
function M.namespace(path)
	local dir = vim.fs.dirname(vim.fs.normalize(path))
	local csproj = vim.fs.find(function(name)
		return name:lower():match("%.csproj$") ~= nil
	end, { path = dir, upward = true, type = "file", limit = 1 })[1]
	if not csproj then
		return identifier(vim.fs.basename(dir))
	end

	local namespace = root_namespace(csproj)
	local project_dir = vim.fs.dirname(vim.fs.normalize(csproj))
	for folder in dir:sub(#project_dir + 2):gmatch("[^/]+") do
		-- A folder called "V1.0" contributes two segments, as in Visual Studio.
		namespace = namespace .. "." .. dotted(folder)
	end
	return namespace
end

-- A file-scoped namespace has to come before any other code, so only add one
-- when nothing but usings, comments, directives and assembly attributes is
-- there. `row` (1-based) is the line holding the trigger itself.
local function wants_namespace(row)
	local in_comment = false
	for i, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
		local text = vim.trim((line:gsub("^\239\187\191", "")))
		if i == row or text == "" then
			-- skip
		elseif in_comment then
			in_comment = not text:find("*/", 1, true)
		elseif text:sub(1, 2) == "/*" then
			in_comment = not text:find("*/", 1, true)
		elseif
			not (
				text:match("^//")
				or text:match("^#")
				or text:match("^using%s")
				or text:match("^global%s+using%s")
				or text:match("^%[%s*assembly%s*:")
				or text:match("^%[%s*module%s*:")
			)
		then
			return false
		end
	end
	return true
end

-- Name of the type the cursor is inside, for constructors.
local function enclosing_type(row)
	for i = row - 1, 1, -1 do
		local line = vim.api.nvim_buf_get_lines(0, i - 1, i, false)[1]
		local code = line:gsub("//.*", "")
		local name = code:match("%f[%w]record%s+class%s+([%a_][%w_]*)")
			or code:match("%f[%w]record%s+struct%s+([%a_][%w_]*)")
			or code:match("%f[%w]class%s+([%a_][%w_]*)")
			or code:match("%f[%w]struct%s+([%a_][%w_]*)")
			or code:match("%f[%w]record%s+([%a_][%w_]*)")
		if name then
			return name
		end
	end
end

function M.context(row)
	local path = vim.api.nvim_buf_get_name(0)
	local file = path ~= "" and vim.fs.basename(vim.fs.normalize(path)) or "MyType.cs"
	-- "Home.razor.cs" and "Ticket.Partial.cs" both describe the first part.
	local name = identifier(file:match("^[^.]+") or "MyType")
	local code_behind = file:match("%.razor%.cs$") or file:match("%.cshtml%.cs$")
	return {
		name = escape(name),
		-- IFoo.cs -> IFoo, Foo.cs -> IFoo
		interface = escape(name:match("^I%u") and name or "I" .. name),
		-- TicketEndpoints.cs -> Ticket
		stem = function(suffix)
			local stem = #name > #suffix and name:sub(-#suffix) == suffix and name:sub(1, -#suffix - 1) or name
			return escape(stem)
		end,
		enclosing = escape(enclosing_type(row) or name),
		-- Code-behind shares its class with the generated half.
		modifier = code_behind and "partial" or "sealed",
		path = path,
		row = row,
	}
end

-- Final body for a snippet, namespace included.
function M.body(snippet, ctx)
	local body = type(snippet.body) == "function" and snippet.body(ctx) or snippet.body
	if snippet.type and ctx.path ~= "" and wants_namespace(ctx.row) then
		body = "namespace " .. escape(M.namespace(ctx.path)) .. ";\n\n" .. body
	end
	return body
end

local function type_body(declaration, inside)
	return function(ctx)
		local head = declaration:gsub("{(%w+)}", ctx)
		return head .. "\n{\n\t" .. (inside or "$0") .. "\n}"
	end
end

M.snippets = {
	-- Types (these add the namespace) --------------------------------------
	class = { type = true, desc = "sealed class", body = type_body("public {modifier} class ${1:{name}}") },
	oclass = { type = true, desc = "open (non-sealed) class", body = type_body("public class ${1:{name}}") },
	sclass = { type = true, desc = "static class", body = type_body("public static class ${1:{name}}") },
	aclass = { type = true, desc = "abstract class", body = type_body("public abstract class ${1:{name}}") },
	pclass = { type = true, desc = "partial class", body = type_body("public partial class ${1:{name}}") },
	interface = { type = true, desc = "interface", body = type_body("public interface ${1:{interface}}") },
	enum = { type = true, desc = "enum", body = type_body("public enum ${1:{name}}") },
	struct = { type = true, desc = "readonly struct", body = type_body("public readonly struct ${1:{name}}") },
	record = {
		type = true,
		desc = "sealed positional record",
		body = function(ctx)
			return "public sealed record ${1:" .. ctx.name .. "}($2);$0"
		end,
	},
	recordc = { type = true, desc = "sealed record with a body", body = type_body("public sealed record ${1:{name}}") },
	records = {
		type = true,
		desc = "readonly record struct",
		body = function(ctx)
			return "public readonly record struct ${1:" .. ctx.name .. "}($2);$0"
		end,
	},
	service = {
		type = true,
		desc = "class with a primary constructor and logger",
		body = function(ctx)
			return "public sealed class ${1:" .. ctx.name .. "}(\n\tILogger<$1> logger)\n{\n\t$0\n}"
		end,
	},
	options = {
		type = true,
		desc = "options class with its section name",
		body = function(ctx)
			return "public sealed class ${1:"
				.. ctx.name
				.. '}\n{\n\tpublic const string SectionName = "${2:'
				.. ctx.stem("Options")
				.. '}";\n\n\t$0\n}'
		end,
	},
	endpoints = {
		type = true,
		desc = "minimal API endpoint mapping",
		body = function(ctx)
			return "public static class ${1:"
				.. ctx.name
				.. "}\n{\n\tpublic static void Map$1(this IEndpointRouteBuilder app)\n\t{\n\t\t$0\n\t}\n}"
		end,
	},
	diext = {
		type = true,
		desc = "IServiceCollection extension class",
		body = function(ctx)
			return "public static class ${1:"
				.. ctx.name
				.. "}\n{\n\tpublic static IServiceCollection Add${2:"
				.. ctx.stem("ServiceCollectionExtensions")
				.. "}(this IServiceCollection services)\n\t{\n\t\t$0\n\n\t\treturn services;\n\t}\n}"
		end,
	},
	worker = {
		type = true,
		desc = "BackgroundService",
		body = function(ctx)
			return "public sealed class ${1:"
				.. ctx.name
				.. "}(\n\tILogger<$1> logger) : BackgroundService\n{\n"
				.. "\tprotected override async Task ExecuteAsync(CancellationToken stoppingToken)\n\t{\n\t\t$0\n\t}\n}"
		end,
	},
	exception = {
		type = true,
		desc = "exception class",
		body = function(ctx)
			return "public sealed class ${1:"
				.. ctx.name
				.. "}(string message, Exception? innerException = null)\n\t: Exception(message, innerException);$0"
		end,
	},
	testclass = {
		type = true,
		desc = "xUnit test class",
		body = function(ctx)
			return "public sealed class ${1:" .. ctx.name .. "}\n{\n\t[Fact]\n\tpublic void ${2:Does_something}()\n\t{\n\t\t$0\n\t}\n}"
		end,
	},
	ns = {
		desc = "namespace from the folder",
		body = function(ctx)
			return "namespace " .. (ctx.path ~= "" and escape(M.namespace(ctx.path)) or "$1") .. ";\n\n$0"
		end,
	},

	-- Members --------------------------------------------------------------
	ctor = {
		desc = "constructor",
		body = function(ctx)
			return "public " .. ctx.enclosing .. "($1)\n{\n\t$0\n}"
		end,
	},
	prop = { desc = "property { get; set; }", body = "public ${1:string} ${2:Name} { get; set; }$0" },
	propi = { desc = "property { get; init; }", body = "public ${1:string} ${2:Name} { get; init; }$0" },
	propr = { desc = "required property", body = "public required ${1:string} ${2:Name} { get; init; }$0" },
	propg = { desc = "expression-bodied property", body = "public ${1:string} ${2:Name} => $0;" },
	field = { desc = "private readonly field", body = "private readonly ${1:string} _${2:name};$0" },
	const = { desc = "constant", body = "public const ${1:string} ${2:Name} = $0;" },
	method = { desc = "method", body = "public ${1:void} ${2:Name}($3)\n{\n\t$0\n}" },
	amethod = {
		desc = "async method with a cancellation token",
		body = "public async ${1:Task} ${2:Name}Async(${3:CancellationToken ct = default})\n{\n\t$0\n}",
	},
	fact = { desc = "xUnit fact", body = "[Fact]\npublic void ${1:Does_something}()\n{\n\t$0\n}" },
	theory = {
		desc = "xUnit theory",
		body = "[Theory]\n[InlineData($1)]\npublic void ${2:Does_something}($3)\n{\n\t$0\n}",
	},
	summary = { desc = "XML doc summary", body = "/// <summary>\n/// $0\n/// </summary>" },

	-- Statements -----------------------------------------------------------
	["if"] = { desc = "if", body = "if ($1)\n{\n\t$0\n}" },
	["for"] = { desc = "for", body = "for (var ${1:i} = 0; $1 < ${2:count}; $1++)\n{\n\t$0\n}" },
	foreach = { desc = "foreach", body = "foreach (var ${1:item} in ${2:items})\n{\n\t$0\n}" },
	["while"] = { desc = "while", body = "while ($1)\n{\n\t$0\n}" },
	switch = { desc = "switch", body = "switch ($1)\n{\n\tcase $2:\n\t\t$0\n\t\tbreak;\n}" },
	try = { desc = "try/catch", body = "try\n{\n\t$0\n}\ncatch (${1:Exception} ex)\n{\n\t$2\n}" },
	tryf = { desc = "try/finally", body = "try\n{\n\t$0\n}\nfinally\n{\n\t$1\n}" },
	cw = { desc = "Console.WriteLine", body = "Console.WriteLine($1);$0" },
}

return M
