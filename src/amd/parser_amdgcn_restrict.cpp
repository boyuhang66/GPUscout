#include "amdgcn_instructions.hpp"
#include "../utilities/helper.hpp"
#include "../utilities/json.hpp"

#include <unordered_map>
#include <iostream>
#include <fstream>
#include <string>
#include <vector>
#include <regex>
#include <tuple>
#include <set>

using json = nlohmann::json;

/// @brief the structure contains information about the source code location of instructions in the assembly
struct location
{
    int line_num;
    std::string file_name;
};

struct reg
{
    bool is_used;        // indicates if the register is used for anything other than loading data from
                         // global memory
    std::string reg_num; // register number
    location loc;             // source code line number corresponding to the assembly instruction that uses
                         // this register
    std::string PC_offset;
};

/// @brief          detect registers that are only used to load data from global memory
/// @param filename assembly file
/// @return         map storing register information for registers that load data from global memory
inline std::unordered_map<std::string, std::vector<reg>>
parser_restrict(const std::string &filename)
{
    std::fstream file(filename, std::ios::in);
    std::unordered_map<std::string, std::vector<reg>> reg_map;
    std::vector<reg> reg_vec;

    location loc_obj;
    std::string krn_name;

    std::string line;
    if (file.is_open())
    {
        while (std::getline(file, line))
        {
            std::smatch match;

            if (std::regex_search(line, match, regex_krn_name))
            {
                reg_vec.clear();

                krn_name = match[1].str();
            }

            // Skip the assembly header before the first kernel symbol.
            // Otherwise, the parser creates a map entry with an empty key.
            if (krn_name.empty())
            {
                continue;
            }

            if (std::regex_search(line, match, regex_loc))
            {
                loc_obj.line_num = std::stoi(match[2].str());
                loc_obj.file_name = match[1].str();
            }


            if (std::regex_search(line, match, regex_FLAT("(global_load\\w*)")) ||
                std::regex_search(line, match, regex_MIMG("(image_load\\w*)", "((?!s\\[0:3\\])[\\w\\[\\]:\\-]+)")) ||
                std::regex_search(line, match, regex_MUBUF("(buffer_load\\w*)", "((?!s\\[0:3\\])[\\w\\[\\]:\\-]+)")) ||
                std::regex_search(line, match, regex_MTBUF("(tbuffer_load_format\\w*)",
                                                           "((?!s\\[0:3\\])[\\w\\[\\]:\\-]+)")))
            {
                std::string vdst = match[2].str();

                auto it = std::find_if(
                    reg_vec.begin(),
                    reg_vec.end(),
                    [&](const auto &i) { return vdst == i.reg_num; }
                );

                if (it == reg_vec.end())
                {
                    reg reg_obj;
                    reg_obj.is_used = false;
                    reg_obj.reg_num = vdst;
                    reg_obj.loc = loc_obj;


                    // The last two captures are the PC offset and instruction encoding, regardless of instruction type, so we can just use the second to last capture for the PC offset.
                    reg_obj.PC_offset = match[match.size() - 2].str();


                    reg_vec.push_back(reg_obj);
                }
            }

            // TODO same logic
            if (std::regex_search(line, match, regex_VOP1("((?:v_rcp|v_sqrt|v_rsq|v_sin|v_cos|v_log|v_exp)\\w*)")) ||
                std::regex_search(line, match, regex_VOP2("((?:v_add|v_mul|v_mad)\\w*)")) ||
                std::regex_search(line, match, regex_VOP3("((?:v_add|v_mul|v_mad|v_fma|v_div_fma|v_rcp|v_sqrt|v_rsq"
                                                          "|v_sin|v_cos|v_log|v_exp)\\w*)")) ||
                std::regex_search(line, match, regex_VOP3P("((?:v_fma|v_mfma)\\w*)")) ||
                std::regex_search(line, match, regex_DS("((?:ds_add|ds_and|ds_dec|ds_inc|ds_max|ds_min|ds_or|ds_rsub"
                                                        "|ds_xor)\\w*)")) ||
                std::regex_search(line, match, regex_FLAT("((?:global_atomic)\\w*)")) ||
                std::regex_search(line, match, regex_MIMG("((?:image_atomic)\\w*)", "([\\w\\[\\]:\\-]+)")) ||
                std::regex_search(line, match, regex_MUBUF("((?:buffer_atomic)\\w*)", "([\\w\\[\\]:\\-]+)")))
            {
                std::string vdst = match[2].str();

                auto it = std::find_if(
                    reg_vec.begin(),
                    reg_vec.end(),
                    [&](const auto &i) { return vdst == i.reg_num; }
                );

                if (it != reg_vec.end())
                {
                    it->is_used = true;
                }
            }

            reg_map[krn_name] = reg_vec;
        }
        file.close();
    }
    else
    {
        std::cout << "==== ERROR" << std::endl;
        std::cout << "====  could not open the file " << filename << std::endl;
    }

    return reg_map;
}

/*!
 * Build the reusable static result for the __restrict__ analysis.
 * All static information required by the final restrict.json output is already contained in "result"
 */
json build_static_restrict_result(const std::unordered_map<std::string, std::vector<reg>>& reg_map)
{
    json static_result = {
        {"candidate_kernels", json::array()},
        {"result", json::object()}
    };

    for (const auto& [krn_name, reg_vec] : reg_map)
    {
        // Skip only the unnamed entry so later kernels are still processed.
        if (krn_name.empty())
        {
            continue;
        }

        json krn_result = {{"occurrences", json::array()}};
        for (const auto& reg_obj : reg_vec)
        {
            if (reg_obj.is_used)
            {
                continue;
            }
            krn_result["occurrences"].push_back({
                {"severity", "INFO"},
                {"pc_offset", reg_obj.PC_offset},
                {"file_name", reg_obj.loc.file_name},
                {"line_number", reg_obj.loc.line_num},
                {"register", reg_obj.reg_num}
            });
        }

        static_result["result"][krn_name] = krn_result;

        if (krn_result["occurrences"].empty())
        {
            continue;
        }

        static_result["candidate_kernels"].push_back(
        {
            {"name", krn_name},
            {"demangled", get_demangled_kernel(krn_name, "c++filt")}
        });

    }
    return static_result;
}

/*!
 * Return true if at least one register could benefit from __restrict__.
 */
bool has_restrict_candidate(const json& static_result)
{
    return !static_result["candidate_kernels"].empty();
}

int main(int argc, char **argv)
{
    /*! Static analysis mode:
     *
     *  1. Parse AMDGCN assembly.
     *  2. Build the reusable static result.
     *  3. Detect whether a __restrict__ candidate exists.
     *  4. Preserve the result for the later full-analysis stage.
     *
     *  exit 0 -> restrict candidate detected
     *  exit 1 -> no restrict candidate detected
     *  exit 2 -> error
     */
    if (argc != 2)
    {
        std::cerr << "Usage: " << argv[0] << " <assembly-file>" << std::endl;
        return 2;
    }

    const std::string assembly = argv[1];
    const auto static_result_file = static_result_path(assembly, "restrict");
    const auto reg_map = parser_restrict(assembly);
    const json static_result = build_static_restrict_result(reg_map);

    if (!save_static_result(static_result_file, static_result))
    {
        std::cerr << "ERROR: Could not save static restrict result to " << static_result_file << std::endl;
        return 2;
    }
    return has_restrict_candidate(static_result) ? 0 : 1;
}

