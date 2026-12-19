/**
 * RegionDict.ets — region dictionary + tiered node-name classifier.
 *
 * Port of the OpenWrt dictionary classifier (analysis-openwrt.md §3.3.1,
 * `pw2-region-detector.lua`) combined with the tier policy layer (§3.3.3).
 *
 * Algorithm (faithful to the source, three subtleties preserved):
 * 1. Pass 1 matches country/territory/flag aliases longest-first. An alias
 *    only counts when its occurrence is NOT already covered by a longer
 *    matched span (so `印度尼西亚` wins over nested `印度` → ID, never IN),
 *    and ASCII aliases are word-boundary aware against `[a-z]` (so `om`
 *    never matches `romania`, `us` never matches `russia`).
 * 2. Pass 2 scans the RAW string for standalone uppercase ISO-2 tokens
 *    (`US` yes, the `US` inside `RUS` no) and accepts only known codes.
 * 3. Pass 3 (cities) runs only when the country pass was inconclusive.
 * If two distinct countries match, the verdict is explicitly `OTHER` with
 * reason `ambiguous` — the node is unclassified, never guessed.
 */

import { RegionMatch, RegionTier } from '../../contracts/ProxyContracts';

/** One alias → ISO-2 code mapping row. */
export interface RegionAliasEntry {
  alias: string;
  code: string;
}

/** Default preferred regions for the US-ChatGPT persona (tier order US > JP > SG > TW). */
export const DEFAULT_PREFERRED_REGIONS: Array<string> = ['US', 'JP', 'SG', 'TW'];

/**
 * Default blocked (sanctioned / high-risk) regions.
 *
 * HK is intentionally absent: it is a legitimate NEAR-region 1st-hop transit
 * (the landing exit is a US residential IP), so blocking it starved the
 * near-only pool. Only sanctioned / high-risk regions stay blocked.
 */
export const DEFAULT_BLOCKED_REGIONS: Array<string> =
  ['MO', 'CN', 'RU', 'IR', 'KP', 'CU', 'SY', 'BY', 'VE', 'MM', 'SD'];

/** Unrecognized / ambiguous region code. */
export const REGION_OTHER = 'OTHER';

export const REASON_COUNTRY = 'country';
export const REASON_CITY = 'city';
export const REASON_AMBIGUOUS = 'ambiguous';
export const REASON_UNRECOGNIZED = 'unrecognized';
export const REASON_SERVER = 'server';

const OTHER_LABEL = '其他';
const AMBIGUOUS_LABEL = '其他/歧义';

/** Country / territory aliases: Chinese names, English names, flags, ISO short forms. */
const COUNTRY_ALIASES: Array<RegionAliasEntry> = [
  { alias: 'united states', code: 'US' }, { alias: 'america', code: 'US' },
  { alias: 'usa', code: 'US' }, { alias: 'us', code: 'US' },
  { alias: '美国', code: 'US' }, { alias: '美國', code: 'US' }, { alias: '🇺🇸', code: 'US' },
  { alias: 'japan', code: 'JP' }, { alias: 'jp', code: 'JP' },
  { alias: '日本', code: 'JP' }, { alias: '🇯🇵', code: 'JP' },
  { alias: 'singapore', code: 'SG' }, { alias: 'sg', code: 'SG' },
  { alias: '新加坡', code: 'SG' }, { alias: '狮城', code: 'SG' }, { alias: '獅城', code: 'SG' },
  { alias: '星洲', code: 'SG' }, { alias: '🇸🇬', code: 'SG' },
  { alias: 'taiwan', code: 'TW' }, { alias: 'taipei', code: 'TW' }, { alias: 'tw', code: 'TW' },
  { alias: '台湾', code: 'TW' }, { alias: '台灣', code: 'TW' }, { alias: '臺灣', code: 'TW' },
  { alias: '台北', code: 'TW' }, { alias: '臺北', code: 'TW' }, { alias: '🇹🇼', code: 'TW' },
  { alias: 'hong kong', code: 'HK' }, { alias: 'hongkong', code: 'HK' }, { alias: 'hk', code: 'HK' },
  { alias: '香港', code: 'HK' }, { alias: '🇭🇰', code: 'HK' },
  { alias: 'macau', code: 'MO' }, { alias: 'macao', code: 'MO' }, { alias: 'mo', code: 'MO' },
  { alias: '澳门', code: 'MO' }, { alias: '澳門', code: 'MO' }, { alias: '🇲🇴', code: 'MO' },
  { alias: 'china', code: 'CN' }, { alias: 'cn', code: 'CN' },
  { alias: '中国', code: 'CN' }, { alias: '中國', code: 'CN' },
  { alias: '大陆', code: 'CN' }, { alias: '大陸', code: 'CN' },
  { alias: '内地', code: 'CN' }, { alias: '內地', code: 'CN' }, { alias: '🇨🇳', code: 'CN' },
  { alias: 'south korea', code: 'KR' }, { alias: 'korea', code: 'KR' }, { alias: 'kr', code: 'KR' },
  { alias: '韩国', code: 'KR' }, { alias: '韓國', code: 'KR' },
  { alias: '南韩', code: 'KR' }, { alias: '南韓', code: 'KR' }, { alias: '🇰🇷', code: 'KR' },
  { alias: 'united kingdom', code: 'GB' }, { alias: 'great britain', code: 'GB' },
  { alias: 'britain', code: 'GB' }, { alias: 'uk', code: 'GB' }, { alias: 'gb', code: 'GB' },
  { alias: '英国', code: 'GB' }, { alias: '英國', code: 'GB' }, { alias: '英格兰', code: 'GB' },
  { alias: '英格蘭', code: 'GB' }, { alias: '🇬🇧', code: 'GB' },
  { alias: 'germany', code: 'DE' }, { alias: 'deutschland', code: 'DE' }, { alias: 'de', code: 'DE' },
  { alias: '德国', code: 'DE' }, { alias: '德國', code: 'DE' }, { alias: '🇩🇪', code: 'DE' },
  { alias: 'france', code: 'FR' }, { alias: 'fr', code: 'FR' },
  { alias: '法国', code: 'FR' }, { alias: '法國', code: 'FR' }, { alias: '🇫🇷', code: 'FR' },
  { alias: 'netherlands', code: 'NL' }, { alias: 'nl', code: 'NL' },
  { alias: '荷兰', code: 'NL' }, { alias: '荷蘭', code: 'NL' }, { alias: '🇳🇱', code: 'NL' },
  { alias: 'canada', code: 'CA' }, { alias: 'ca', code: 'CA' },
  { alias: '加拿大', code: 'CA' }, { alias: '🇨🇦', code: 'CA' },
  { alias: 'australia', code: 'AU' }, { alias: 'au', code: 'AU' },
  { alias: '澳大利亚', code: 'AU' }, { alias: '澳大利亞', code: 'AU' },
  { alias: '澳洲', code: 'AU' }, { alias: '🇦🇺', code: 'AU' },
  { alias: 'india', code: 'IN' }, { alias: 'in', code: 'IN' },
  { alias: '印度', code: 'IN' }, { alias: '🇮🇳', code: 'IN' },
  { alias: 'indonesia', code: 'ID' }, { alias: 'id', code: 'ID' },
  { alias: '印度尼西亚', code: 'ID' }, { alias: '印尼', code: 'ID' }, { alias: '🇮🇩', code: 'ID' },
  { alias: 'romania', code: 'RO' }, { alias: 'ro', code: 'RO' },
  { alias: '罗马尼亚', code: 'RO' }, { alias: '羅馬尼亞', code: 'RO' }, { alias: '🇷🇴', code: 'RO' },
  { alias: 'oman', code: 'OM' }, { alias: 'om', code: 'OM' },
  { alias: '阿曼', code: 'OM' }, { alias: '🇴🇲', code: 'OM' },
  { alias: 'russia', code: 'RU' }, { alias: 'ru', code: 'RU' },
  { alias: '俄罗斯', code: 'RU' }, { alias: '俄羅斯', code: 'RU' },
  { alias: '俄国', code: 'RU' }, { alias: '🇷🇺', code: 'RU' },
  { alias: 'belarus', code: 'BY' }, { alias: 'by', code: 'BY' },
  { alias: '白俄罗斯', code: 'BY' }, { alias: '白俄羅斯', code: 'BY' }, { alias: '🇧🇾', code: 'BY' },
  { alias: 'iran', code: 'IR' }, { alias: 'ir', code: 'IR' },
  { alias: '伊朗', code: 'IR' }, { alias: '🇮🇷', code: 'IR' },
  { alias: 'north korea', code: 'KP' }, { alias: 'kp', code: 'KP' },
  { alias: '朝鲜', code: 'KP' }, { alias: '朝鮮', code: 'KP' },
  { alias: '北朝鲜', code: 'KP' }, { alias: '北韓', code: 'KP' }, { alias: '🇰🇵', code: 'KP' },
  { alias: 'cuba', code: 'CU' }, { alias: 'cu', code: 'CU' },
  { alias: '古巴', code: 'CU' }, { alias: '🇨🇺', code: 'CU' },
  { alias: 'syria', code: 'SY' }, { alias: 'sy', code: 'SY' },
  { alias: '叙利亚', code: 'SY' }, { alias: '敘利亞', code: 'SY' }, { alias: '🇸🇾', code: 'SY' },
  { alias: 'venezuela', code: 'VE' }, { alias: 've', code: 'VE' },
  { alias: '委内瑞拉', code: 'VE' }, { alias: '委內瑞拉', code: 'VE' }, { alias: '🇻🇪', code: 'VE' },
  { alias: 'myanmar', code: 'MM' }, { alias: 'burma', code: 'MM' }, { alias: 'mm', code: 'MM' },
  { alias: '缅甸', code: 'MM' }, { alias: '緬甸', code: 'MM' }, { alias: '🇲🇲', code: 'MM' },
  { alias: 'sudan', code: 'SD' }, { alias: 'sd', code: 'SD' },
  { alias: '苏丹', code: 'SD' }, { alias: '蘇丹', code: 'SD' }, { alias: '🇸🇩', code: 'SD' },
  { alias: 'switzerland', code: 'CH' }, { alias: 'ch', code: 'CH' },
  { alias: '瑞士', code: 'CH' }, { alias: '🇨🇭', code: 'CH' },
  { alias: 'sweden', code: 'SE' }, { alias: 'se', code: 'SE' },
  { alias: '瑞典', code: 'SE' }, { alias: '🇸🇪', code: 'SE' },
  { alias: 'norway', code: 'NO' }, { alias: 'no', code: 'NO' },
  { alias: '挪威', code: 'NO' }, { alias: '🇳🇴', code: 'NO' },
  { alias: 'finland', code: 'FI' }, { alias: 'fi', code: 'FI' },
  { alias: '芬兰', code: 'FI' }, { alias: '🇫🇮', code: 'FI' },
  { alias: 'italy', code: 'IT' }, { alias: 'it', code: 'IT' },
  { alias: '意大利', code: 'IT' }, { alias: '義大利', code: 'IT' }, { alias: '🇮🇹', code: 'IT' },
  { alias: 'spain', code: 'ES' }, { alias: 'es', code: 'ES' },
  { alias: '西班牙', code: 'ES' }, { alias: '🇪🇸', code: 'ES' },
  { alias: 'brazil', code: 'BR' }, { alias: 'br', code: 'BR' },
  { alias: '巴西', code: 'BR' }, { alias: '🇧🇷', code: 'BR' },
  { alias: 'mexico', code: 'MX' }, { alias: 'mx', code: 'MX' },
  { alias: '墨西哥', code: 'MX' }, { alias: '🇲🇽', code: 'MX' },
  { alias: 'argentina', code: 'AR' }, { alias: 'ar', code: 'AR' },
  { alias: '阿根廷', code: 'AR' }, { alias: '🇦🇷', code: 'AR' },
  { alias: 'vietnam', code: 'VN' }, { alias: 'vn', code: 'VN' },
  { alias: '越南', code: 'VN' }, { alias: '🇻🇳', code: 'VN' },
  { alias: 'thailand', code: 'TH' }, { alias: 'th', code: 'TH' },
  { alias: '泰国', code: 'TH' }, { alias: '泰國', code: 'TH' }, { alias: '🇹🇭', code: 'TH' },
  { alias: 'malaysia', code: 'MY' }, { alias: 'my', code: 'MY' },
  { alias: '马来西亚', code: 'MY' }, { alias: '馬來西亞', code: 'MY' },
  { alias: '大马', code: 'MY' }, { alias: '大馬', code: 'MY' }, { alias: '🇲🇾', code: 'MY' },
  { alias: 'philippines', code: 'PH' }, { alias: 'ph', code: 'PH' },
  { alias: '菲律宾', code: 'PH' }, { alias: '菲律賓', code: 'PH' }, { alias: '🇵🇭', code: 'PH' },
  { alias: 'turkey', code: 'TR' }, { alias: 'turkiye', code: 'TR' }, { alias: 'tr', code: 'TR' },
  { alias: '土耳其', code: 'TR' }, { alias: '🇹🇷', code: 'TR' },
  { alias: 'united arab emirates', code: 'AE' }, { alias: 'uae', code: 'AE' }, { alias: 'ae', code: 'AE' },
  { alias: '阿联酋', code: 'AE' }, { alias: '阿聯酋', code: 'AE' },
  { alias: '迪拜', code: 'AE' }, { alias: '杜拜', code: 'AE' }, { alias: '🇦🇪', code: 'AE' },
  { alias: 'israel', code: 'IL' }, { alias: 'il', code: 'IL' },
  { alias: '以色列', code: 'IL' }, { alias: '🇮🇱', code: 'IL' },
  { alias: 'south africa', code: 'ZA' }, { alias: 'za', code: 'ZA' },
  { alias: '南非', code: 'ZA' }, { alias: '🇿🇦', code: 'ZA' },
  { alias: 'new zealand', code: 'NZ' }, { alias: 'nz', code: 'NZ' },
  { alias: '新西兰', code: 'NZ' }, { alias: '新西蘭', code: 'NZ' },
  { alias: '纽西兰', code: 'NZ' }, { alias: '紐西蘭', code: 'NZ' }, { alias: '🇳🇿', code: 'NZ' },
  { alias: 'ireland', code: 'IE' }, { alias: 'ie', code: 'IE' },
  { alias: '爱尔兰', code: 'IE' }, { alias: '愛爾蘭', code: 'IE' }, { alias: '🇮🇪', code: 'IE' },
  { alias: 'poland', code: 'PL' }, { alias: 'pl', code: 'PL' },
  { alias: '波兰', code: 'PL' }, { alias: '波蘭', code: 'PL' }, { alias: '🇵🇱', code: 'PL' },
  { alias: 'ukraine', code: 'UA' }, { alias: 'ua', code: 'UA' },
  { alias: '乌克兰', code: 'UA' }, { alias: '烏克蘭', code: 'UA' }, { alias: '🇺🇦', code: 'UA' },
  // Secondary coverage (the "etc." tail of the OpenWrt dictionary).
  { alias: 'cambodia', code: 'KH' }, { alias: '柬埔寨', code: 'KH' }, { alias: '🇰🇭', code: 'KH' },
  { alias: 'laos', code: 'LA' }, { alias: '老挝', code: 'LA' }, { alias: '老撾', code: 'LA' },
  { alias: 'nepal', code: 'NP' }, { alias: '尼泊尔', code: 'NP' }, { alias: '🇳🇵', code: 'NP' },
  { alias: 'pakistan', code: 'PK' }, { alias: '巴基斯坦', code: 'PK' }, { alias: '🇵🇰', code: 'PK' },
  { alias: 'bangladesh', code: 'BD' }, { alias: '孟加拉', code: 'BD' }, { alias: '🇧🇩', code: 'BD' },
  { alias: 'sri lanka', code: 'LK' }, { alias: '斯里兰卡', code: 'LK' }, { alias: '斯里蘭卡', code: 'LK' },
  { alias: 'kazakhstan', code: 'KZ' }, { alias: '哈萨克斯坦', code: 'KZ' }, { alias: '🇰🇿', code: 'KZ' },
  { alias: 'mongolia', code: 'MN' }, { alias: '蒙古', code: 'MN' }, { alias: '🇲🇳', code: 'MN' },
  { alias: 'austria', code: 'AT' }, { alias: 'at', code: 'AT' },
  { alias: '奥地利', code: 'AT' }, { alias: '奧地利', code: 'AT' }, { alias: '🇦🇹', code: 'AT' },
  { alias: 'belgium', code: 'BE' }, { alias: 'be', code: 'BE' },
  { alias: '比利时', code: 'BE' }, { alias: '比利時', code: 'BE' }, { alias: '🇧🇪', code: 'BE' },
  { alias: 'denmark', code: 'DK' }, { alias: 'dk', code: 'DK' },
  { alias: '丹麦', code: 'DK' }, { alias: '丹麥', code: 'DK' }, { alias: '🇩🇰', code: 'DK' },
  { alias: 'czech', code: 'CZ' }, { alias: 'cz', code: 'CZ' },
  { alias: '捷克', code: 'CZ' }, { alias: '🇨🇿', code: 'CZ' },
  { alias: 'hungary', code: 'HU' }, { alias: 'hu', code: 'HU' },
  { alias: '匈牙利', code: 'HU' }, { alias: '🇭🇺', code: 'HU' },
  { alias: 'portugal', code: 'PT' }, { alias: 'pt', code: 'PT' },
  { alias: '葡萄牙', code: 'PT' }, { alias: '🇵🇹', code: 'PT' },
  { alias: 'greece', code: 'GR' }, { alias: 'gr', code: 'GR' },
  { alias: '希腊', code: 'GR' }, { alias: '希臘', code: 'GR' }, { alias: '🇬🇷', code: 'GR' },
  { alias: 'luxembourg', code: 'LU' }, { alias: 'lu', code: 'LU' },
  { alias: '卢森堡', code: 'LU' }, { alias: '盧森堡', code: 'LU' },
  { alias: 'bulgaria', code: 'BG' }, { alias: 'bg', code: 'BG' },
  { alias: '保加利亚', code: 'BG' }, { alias: '保加利亞', code: 'BG' },
  { alias: 'estonia', code: 'EE' }, { alias: 'ee', code: 'EE' },
  { alias: '爱沙尼亚', code: 'EE' }, { alias: '愛沙尼亞', code: 'EE' },
  { alias: 'latvia', code: 'LV' }, { alias: 'lv', code: 'LV' },
  { alias: '拉脱维亚', code: 'LV' }, { alias: '拉脫維亞', code: 'LV' },
  { alias: 'lithuania', code: 'LT' }, { alias: 'lt', code: 'LT' },
  { alias: '立陶宛', code: 'LT' }, { alias: '🇱🇹', code: 'LT' },
  { alias: 'chile', code: 'CL' }, { alias: 'cl', code: 'CL' },
  { alias: '智利', code: 'CL' }, { alias: '🇨🇱', code: 'CL' },
  { alias: 'colombia', code: 'CO' }, { alias: 'co', code: 'CO' },
  { alias: '哥伦比亚', code: 'CO' }, { alias: '哥倫比亞', code: 'CO' },
  { alias: 'peru', code: 'PE' }, { alias: 'pe', code: 'PE' },
  { alias: '秘鲁', code: 'PE' }, { alias: '秘魯', code: 'PE' },
  { alias: 'egypt', code: 'EG' }, { alias: 'eg', code: 'EG' },
  { alias: '埃及', code: 'EG' }, { alias: '🇪🇬', code: 'EG' },
  { alias: 'nigeria', code: 'NG' }, { alias: 'ng', code: 'NG' },
  { alias: '尼日利亚', code: 'NG' }, { alias: '尼日利亞', code: 'NG' },
  { alias: 'kenya', code: 'KE' }, { alias: 'ke', code: 'KE' },
  { alias: '肯尼亚', code: 'KE' }, { alias: '肯尼亞', code: 'KE' },
  { alias: 'morocco', code: 'MA' }, { alias: 'ma', code: 'MA' },
  { alias: '摩洛哥', code: 'MA' }, { alias: '🇲🇦', code: 'MA' },
  { alias: 'algeria', code: 'DZ' }, { alias: 'dz', code: 'DZ' },
  { alias: '阿尔及利亚', code: 'DZ' }, { alias: '阿爾及利亞', code: 'DZ' },
  { alias: 'qatar', code: 'QA' }, { alias: 'qa', code: 'QA' },
  { alias: '卡塔尔', code: 'QA' }, { alias: '卡塔爾', code: 'QA' },
  { alias: 'kuwait', code: 'KW' }, { alias: 'kw', code: 'KW' },
  { alias: '科威特', code: 'KW' }, { alias: '🇰🇼', code: 'KW' },
  { alias: 'bahrain', code: 'BH' }, { alias: 'bh', code: 'BH' },
  { alias: '巴林', code: 'BH' }, { alias: '🇧🇭', code: 'BH' },
  { alias: 'jordan', code: 'JO' }, { alias: 'jo', code: 'JO' },
  { alias: '约旦', code: 'JO' }, { alias: '約旦', code: 'JO' },
  { alias: 'lebanon', code: 'LB' }, { alias: 'lb', code: 'LB' },
  { alias: '黎巴嫩', code: 'LB' }, { alias: '🇱🇧', code: 'LB' },
  { alias: 'iraq', code: 'IQ' }, { alias: 'iq', code: 'IQ' },
  { alias: '伊拉克', code: 'IQ' }, { alias: '🇮🇶', code: 'IQ' },
  { alias: 'saudi arabia', code: 'SA' }, { alias: 'sa', code: 'SA' },
  { alias: '沙特', code: 'SA' }, { alias: '沙特阿拉伯', code: 'SA' }, { alias: '🇸🇦', code: 'SA' }
];

/** Major city aliases — only consulted when the country pass is inconclusive. */
const CITY_ALIASES: Array<RegionAliasEntry> = [
  // US — 35 major cities + tech-hub aliases.
  { alias: 'new york', code: 'US' }, { alias: 'newyork', code: 'US' }, { alias: '纽约', code: 'US' },
  { alias: 'los angeles', code: 'US' }, { alias: 'losangeles', code: 'US' },
  { alias: '洛杉矶', code: 'US' }, { alias: '洛城', code: 'US' },
  { alias: 'chicago', code: 'US' }, { alias: '芝加哥', code: 'US' },
  { alias: 'houston', code: 'US' }, { alias: '休斯敦', code: 'US' }, { alias: '休斯顿', code: 'US' },
  { alias: 'phoenix', code: 'US' }, { alias: '凤凰城', code: 'US' },
  { alias: 'philadelphia', code: 'US' }, { alias: '费城', code: 'US' },
  { alias: 'san antonio', code: 'US' }, { alias: '圣安东尼奥', code: 'US' },
  { alias: 'san diego', code: 'US' }, { alias: '圣迭戈', code: 'US' },
  { alias: 'dallas', code: 'US' }, { alias: '达拉斯', code: 'US' },
  { alias: 'san jose', code: 'US' }, { alias: '圣何塞', code: 'US' },
  { alias: 'austin', code: 'US' }, { alias: '奥斯汀', code: 'US' },
  { alias: 'jacksonville', code: 'US' }, { alias: '杰克逊维尔', code: 'US' },
  { alias: 'fort worth', code: 'US' }, { alias: '沃斯堡', code: 'US' },
  { alias: 'columbus', code: 'US' }, { alias: '哥伦布', code: 'US' },
  { alias: 'charlotte', code: 'US' }, { alias: '夏洛特', code: 'US' },
  { alias: 'san francisco', code: 'US' }, { alias: '旧金山', code: 'US' }, { alias: '三藩市', code: 'US' },
  { alias: 'indianapolis', code: 'US' }, { alias: '印第安纳波利斯', code: 'US' },
  { alias: 'seattle', code: 'US' }, { alias: '西雅图', code: 'US' },
  { alias: 'denver', code: 'US' }, { alias: '丹佛', code: 'US' },
  { alias: 'washington', code: 'US' }, { alias: '华盛顿', code: 'US' },
  { alias: 'boston', code: 'US' }, { alias: '波士顿', code: 'US' },
  { alias: 'nashville', code: 'US' }, { alias: '纳什维尔', code: 'US' },
  { alias: 'detroit', code: 'US' }, { alias: '底特律', code: 'US' },
  { alias: 'portland', code: 'US' }, { alias: '波特兰', code: 'US' },
  { alias: 'las vegas', code: 'US' }, { alias: '拉斯维加斯', code: 'US' },
  { alias: 'memphis', code: 'US' }, { alias: '孟菲斯', code: 'US' },
  { alias: 'louisville', code: 'US' }, { alias: '路易斯维尔', code: 'US' },
  { alias: 'baltimore', code: 'US' }, { alias: '巴尔的摩', code: 'US' },
  { alias: 'milwaukee', code: 'US' }, { alias: '密尔沃基', code: 'US' },
  { alias: 'albuquerque', code: 'US' }, { alias: '阿尔伯克基', code: 'US' },
  { alias: 'tucson', code: 'US' }, { alias: '图森', code: 'US' },
  { alias: 'fresno', code: 'US' }, { alias: '弗雷斯诺', code: 'US' },
  { alias: 'sacramento', code: 'US' }, { alias: '萨克拉门托', code: 'US' },
  { alias: 'oklahoma city', code: 'US' }, { alias: '俄克拉何马城', code: 'US' },
  { alias: 'el paso', code: 'US' }, { alias: '埃尔帕索', code: 'US' },
  { alias: 'ashburn', code: 'US' }, { alias: '阿什本', code: 'US' },
  { alias: 'silicon valley', code: 'US' }, { alias: '硅谷', code: 'US' },
  { alias: 'santa clara', code: 'US' }, { alias: '圣克拉拉', code: 'US' },
  { alias: 'fremont', code: 'US' }, { alias: '弗里蒙特', code: 'US' },
  { alias: 'kansas city', code: 'US' }, { alias: '堪萨斯城', code: 'US' },
  { alias: 'lenexa', code: 'US' }, { alias: 'buffalo', code: 'US' }, { alias: '水牛城', code: 'US' },
  { alias: 'los gatos', code: 'US' }, { alias: 'latham', code: 'US' }, { alias: 'virginia', code: 'US' },
  { alias: '弗吉尼亚', code: 'US' }, { alias: '盐湖城', code: 'US' },
  // JP.
  { alias: 'tokyo', code: 'JP' }, { alias: '东京', code: 'JP' }, { alias: '東京', code: 'JP' },
  { alias: 'osaka', code: 'JP' }, { alias: '大阪', code: 'JP' },
  { alias: 'nagoya', code: 'JP' }, { alias: '名古屋', code: 'JP' },
  { alias: 'sapporo', code: 'JP' }, { alias: '札幌', code: 'JP' },
  { alias: 'fukuoka', code: 'JP' }, { alias: '福冈', code: 'JP' }, { alias: '福岡', code: 'JP' },
  { alias: 'yokohama', code: 'JP' }, { alias: '横滨', code: 'JP' }, { alias: '横浜', code: 'JP' },
  { alias: 'kyoto', code: 'JP' }, { alias: '京都', code: 'JP' },
  { alias: 'kobe', code: 'JP' }, { alias: '神户', code: 'JP' }, { alias: '神戶', code: 'JP' },
  { alias: 'kawasaki', code: 'JP' }, { alias: '川崎', code: 'JP' },
  { alias: 'hiroshima', code: 'JP' }, { alias: '广岛', code: 'JP' }, { alias: '廣島', code: 'JP' },
  { alias: 'sendai', code: 'JP' }, { alias: '仙台', code: 'JP' },
  { alias: 'okinawa', code: 'JP' }, { alias: '冲绳', code: 'JP' }, { alias: '沖縄', code: 'JP' },
  { alias: 'saitama', code: 'JP' }, { alias: '埼玉', code: 'JP' },
  { alias: 'chiba', code: 'JP' }, { alias: '千叶', code: 'JP' }, { alias: '千葉', code: 'JP' },
  { alias: 'shizuoka', code: 'JP' }, { alias: '静冈', code: 'JP' }, { alias: '靜岡', code: 'JP' },
  { alias: 'kumamoto', code: 'JP' }, { alias: '熊本', code: 'JP' },
  // KR.
  { alias: 'seoul', code: 'KR' }, { alias: '首尔', code: 'KR' }, { alias: '首爾', code: 'KR' },
  { alias: 'busan', code: 'KR' }, { alias: '釜山', code: 'KR' },
  { alias: 'incheon', code: 'KR' }, { alias: '仁川', code: 'KR' },
  { alias: 'daegu', code: 'KR' }, { alias: '大邱', code: 'KR' },
  { alias: 'chuncheon', code: 'KR' }, { alias: '春川', code: 'KR' },
  // TW.
  { alias: 'kaohsiung', code: 'TW' }, { alias: '高雄', code: 'TW' },
  { alias: 'taichung', code: 'TW' }, { alias: '台中', code: 'TW' },
  { alias: 'tainan', code: 'TW' }, { alias: '台南', code: 'TW' },
  { alias: 'taoyuan', code: 'TW' }, { alias: '桃园', code: 'TW' }, { alias: '桃園', code: 'TW' },
  { alias: 'hsinchu', code: 'TW' }, { alias: '新竹', code: 'TW' },
  { alias: 'changhua', code: 'TW' }, { alias: '彰化', code: 'TW' },
  // GB / DE / FR / NL.
  { alias: 'london', code: 'GB' }, { alias: '伦敦', code: 'GB' }, { alias: '倫敦', code: 'GB' },
  { alias: 'manchester', code: 'GB' }, { alias: '曼彻斯特', code: 'GB' }, { alias: '曼徹斯特', code: 'GB' },
  { alias: 'edinburgh', code: 'GB' }, { alias: '爱丁堡', code: 'GB' },
  { alias: 'frankfurt', code: 'DE' }, { alias: '法兰克福', code: 'DE' }, { alias: '法蘭克福', code: 'DE' },
  { alias: 'berlin', code: 'DE' }, { alias: '柏林', code: 'DE' },
  { alias: 'munich', code: 'DE' }, { alias: '慕尼黑', code: 'DE' },
  { alias: 'nuremberg', code: 'DE' }, { alias: '纽伦堡', code: 'DE' },
  { alias: 'paris', code: 'FR' }, { alias: '巴黎', code: 'FR' },
  { alias: 'marseille', code: 'FR' }, { alias: '马赛', code: 'FR' }, { alias: '馬賽', code: 'FR' },
  { alias: 'roubaix', code: 'FR' }, { alias: 'gravelines', code: 'FR' },
  { alias: 'amsterdam', code: 'NL' }, { alias: '阿姆斯特丹', code: 'NL' },
  // CA / AU / NZ.
  { alias: 'toronto', code: 'CA' }, { alias: '多伦多', code: 'CA' }, { alias: '多倫多', code: 'CA' },
  { alias: 'vancouver', code: 'CA' }, { alias: '温哥华', code: 'CA' }, { alias: '溫哥華', code: 'CA' },
  { alias: 'montreal', code: 'CA' }, { alias: '蒙特利尔', code: 'CA' }, { alias: '蒙特婁', code: 'CA' },
  { alias: 'sydney', code: 'AU' }, { alias: '悉尼', code: 'AU' }, { alias: '雪梨', code: 'AU' },
  { alias: 'melbourne', code: 'AU' }, { alias: '墨尔本', code: 'AU' }, { alias: '墨爾本', code: 'AU' },
  { alias: 'perth', code: 'AU' }, { alias: '珀斯', code: 'AU' },
  { alias: 'auckland', code: 'NZ' }, { alias: '奥克兰', code: 'NZ' }, { alias: '奧克蘭', code: 'NZ' },
  // IN / ID / VN / TH / MY / PH.
  { alias: 'mumbai', code: 'IN' }, { alias: '孟买', code: 'IN' }, { alias: '孟買', code: 'IN' },
  { alias: 'delhi', code: 'IN' }, { alias: '德里', code: 'IN' },
  { alias: 'bangalore', code: 'IN' }, { alias: '班加罗尔', code: 'IN' }, { alias: '班加羅爾', code: 'IN' },
  { alias: 'chennai', code: 'IN' }, { alias: '金奈', code: 'IN' },
  { alias: 'hyderabad', code: 'IN' }, { alias: '海得拉巴', code: 'IN' },
  { alias: 'jakarta', code: 'ID' }, { alias: '雅加达', code: 'ID' }, { alias: '雅加達', code: 'ID' },
  { alias: 'surabaya', code: 'ID' }, { alias: '泗水', code: 'ID' },
  { alias: 'hanoi', code: 'VN' }, { alias: '河内', code: 'VN' }, { alias: '河內', code: 'VN' },
  { alias: 'ho chi minh', code: 'VN' }, { alias: '胡志明', code: 'VN' },
  { alias: 'bangkok', code: 'TH' }, { alias: '曼谷', code: 'TH' },
  { alias: 'kuala lumpur', code: 'MY' }, { alias: '吉隆坡', code: 'MY' },
  { alias: 'manila', code: 'PH' }, { alias: '马尼拉', code: 'PH' }, { alias: '馬尼拉', code: 'PH' },
  // RU / UA / PL / TR / AE / IL / ZA / IE.
  { alias: 'moscow', code: 'RU' }, { alias: '莫斯科', code: 'RU' },
  { alias: 'saint petersburg', code: 'RU' }, { alias: 'st petersburg', code: 'RU' },
  { alias: '圣彼得堡', code: 'RU' }, { alias: '聖彼得堡', code: 'RU' },
  { alias: 'minsk', code: 'BY' }, { alias: '明斯克', code: 'BY' },
  { alias: 'tehran', code: 'IR' }, { alias: '德黑兰', code: 'IR' }, { alias: '德黑蘭', code: 'IR' },
  { alias: 'pyongyang', code: 'KP' }, { alias: '平壤', code: 'KP' },
  { alias: 'havana', code: 'CU' }, { alias: '哈瓦那', code: 'CU' },
  { alias: 'damascus', code: 'SY' }, { alias: '大马士革', code: 'SY' }, { alias: '大馬士革', code: 'SY' },
  { alias: 'caracas', code: 'VE' }, { alias: '加拉加斯', code: 'VE' },
  { alias: 'yangon', code: 'MM' }, { alias: '仰光', code: 'MM' },
  { alias: 'khartoum', code: 'SD' }, { alias: '喀土穆', code: 'SD' },
  { alias: 'bucharest', code: 'RO' }, { alias: '布加勒斯特', code: 'RO' },
  { alias: 'muscat', code: 'OM' }, { alias: '马斯喀特', code: 'OM' },
  { alias: 'kyiv', code: 'UA' }, { alias: 'kiev', code: 'UA' },
  { alias: '基辅', code: 'UA' }, { alias: '基輔', code: 'UA' },
  { alias: 'warsaw', code: 'PL' }, { alias: '华沙', code: 'PL' }, { alias: '華沙', code: 'PL' },
  { alias: 'istanbul', code: 'TR' }, { alias: '伊斯坦布尔', code: 'TR' }, { alias: '伊斯坦布爾', code: 'TR' },
  { alias: 'dubai', code: 'AE' }, { alias: 'tel aviv', code: 'IL' },
  { alias: '特拉维夫', code: 'IL' }, { alias: '特拉維夫', code: 'IL' },
  { alias: 'johannesburg', code: 'ZA' }, { alias: '约翰内斯堡', code: 'ZA' }, { alias: '約翰內斯堡', code: 'ZA' },
  { alias: 'dublin', code: 'IE' }, { alias: '都柏林', code: 'IE' },
  { alias: 'zurich', code: 'CH' }, { alias: '苏黎世', code: 'CH' }, { alias: '蘇黎世', code: 'CH' },
  { alias: 'geneva', code: 'CH' }, { alias: '日内瓦', code: 'CH' }, { alias: '日內瓦', code: 'CH' },
  { alias: 'stockholm', code: 'SE' }, { alias: '斯德哥尔摩', code: 'SE' }, { alias: '斯德哥爾摩', code: 'SE' },
  { alias: 'oslo', code: 'NO' }, { alias: '奥斯陆', code: 'NO' }, { alias: '奧斯陸', code: 'NO' },
  { alias: 'helsinki', code: 'FI' }, { alias: '赫尔辛基', code: 'FI' }, { alias: '赫爾辛基', code: 'FI' },
  { alias: 'milan', code: 'IT' }, { alias: '米兰', code: 'IT' }, { alias: '米蘭', code: 'IT' },
  { alias: 'rome', code: 'IT' }, { alias: '罗马', code: 'IT' }, { alias: '羅馬', code: 'IT' },
  { alias: 'madrid', code: 'ES' }, { alias: '马德里', code: 'ES' }, { alias: '馬德里', code: 'ES' },
  { alias: 'barcelona', code: 'ES' }, { alias: '巴塞罗那', code: 'ES' }, { alias: '巴塞羅那', code: 'ES' },
  { alias: 'sao paulo', code: 'BR' }, { alias: '圣保罗', code: 'BR' }, { alias: '聖保羅', code: 'BR' },
  { alias: 'rio', code: 'BR' }, { alias: '里约', code: 'BR' }, { alias: '里約', code: 'BR' },
  { alias: 'mexico city', code: 'MX' }, { alias: '墨西哥城', code: 'MX' },
  { alias: 'buenos aires', code: 'AR' }, { alias: '布宜诺斯艾利斯', code: 'AR' }, { alias: '布宜諾斯艾利斯', code: 'AR' },
  // CN major cities (blocked tier by default, but still classified).
  { alias: 'shanghai', code: 'CN' }, { alias: '上海', code: 'CN' },
  { alias: 'beijing', code: 'CN' }, { alias: '北京', code: 'CN' },
  { alias: 'guangzhou', code: 'CN' }, { alias: '广州', code: 'CN' }, { alias: '廣州', code: 'CN' },
  { alias: 'shenzhen', code: 'CN' }, { alias: '深圳', code: 'CN' },
  { alias: 'hangzhou', code: 'CN' }, { alias: '杭州', code: 'CN' },
  { alias: 'nanjing', code: 'CN' }, { alias: '南京', code: 'CN' },
  { alias: 'chengdu', code: 'CN' }, { alias: '成都', code: 'CN' },
  { alias: 'chongqing', code: 'CN' }, { alias: '重庆', code: 'CN' }, { alias: '重慶', code: 'CN' },
  { alias: 'qingdao', code: 'CN' }, { alias: '青岛', code: 'CN' }, { alias: '青島', code: 'CN' },
  { alias: 'wuhan', code: 'CN' }, { alias: '武汉', code: 'CN' }, { alias: '武漢', code: 'CN' },
  { alias: 'xian', code: 'CN' }, { alias: '西安', code: 'CN' },
  { alias: 'xiamen', code: 'CN' }, { alias: '厦门', code: 'CN' }, { alias: '廈門', code: 'CN' }
];

/**
 * Extended country aliases: ISO-3 codes, additional EN spellings and regions
 * the original OpenWrt dictionary did not carry (Albania).
 */
const COUNTRY_EXTRA_ALIASES: Array<RegionAliasEntry> = [
  // ISO-3 + alternate EN spellings for the core travel regions.
  { alias: 'hkg', code: 'HK' }, { alias: 'twn', code: 'TW' }, { alias: 'jpn', code: 'JP' },
  { alias: 'sgp', code: 'SG' }, { alias: 'kor', code: 'KR' }, { alias: 'gbr', code: 'GB' },
  { alias: 'deu', code: 'DE' }, { alias: 'fra', code: 'DE' },
  // Albania.
  { alias: 'albania', code: 'AL' }, { alias: 'al', code: 'AL' },
  { alias: '阿尔巴尼亚', code: 'AL' }, { alias: '阿爾巴尼亞', code: 'AL' }, { alias: '🇦🇱', code: 'AL' }
];

/**
 * Extended city / metro / IATA aliases.
 *
 * These are only consulted when the country pass is inconclusive, so a name
 * that already carries `美国` / `日本` can never be re-routed by a city word.
 * They exist for the REAL airport naming style (`V美国 01`, `AWS-JP10`,
 * `IEPL香港02`, `US-LAX-01`) and double as the search-alias vocabulary so
 * typing `LAX`, `SJC`, `东京` or `狮城` filters the matching region.
 */
const CITY_EXTRA_ALIASES: Array<RegionAliasEntry> = [
  // HK — districts + carrier names.
  { alias: 'hkg', code: 'HK' }, { alias: 'kowloon', code: 'HK' },
  { alias: '九龙', code: 'HK' }, { alias: '九龍', code: 'HK' },
  { alias: '沙田', code: 'HK' }, { alias: 'shatin', code: 'HK' },
  { alias: '荃湾', code: 'HK' }, { alias: '荃灣', code: 'HK' },
  { alias: '葵涌', code: 'HK' }, { alias: '将军澳', code: 'HK' }, { alias: '將軍澳', code: 'HK' },
  { alias: 'hkbn', code: 'HK' }, { alias: 'hkt', code: 'HK' }, { alias: 'pccw', code: 'HK' },
  // TW — IATA + cities + carriers.
  { alias: 'tpe', code: 'TW' }, { alias: 'khh', code: 'TW' },
  { alias: '臺中', code: 'TW' }, { alias: '台南', code: 'TW' }, { alias: '臺南', code: 'TW' },
  { alias: '新北', code: 'TW' }, { alias: 'hinet', code: 'TW' }, { alias: 'cht', code: 'TW' },
  // JP — IATA + cities + carriers.
  { alias: 'nrt', code: 'JP' }, { alias: 'hnd', code: 'JP' }, { alias: 'kix', code: 'JP' },
  { alias: 'itm', code: 'JP' }, { alias: 'fuk', code: 'JP' }, { alias: 'cts', code: 'JP' },
  { alias: 'tyo', code: 'JP' }, { alias: 'osa', code: 'JP' },
  { alias: 'softbank', code: 'JP' }, { alias: 'kddi', code: 'JP' },
  { alias: 'iij', code: 'JP' }, { alias: 'ntt', code: 'JP' },
  // SG — IATA + districts.
  { alias: 'sin', code: 'SG' }, { alias: 'jurong', code: 'SG' }, { alias: 'changi', code: 'SG' },
  // KR — IATA + cities.
  { alias: 'icn', code: 'KR' }, { alias: 'gmp', code: 'KR' }, { alias: 'pus', code: 'KR' },
  // US — IATA, metro names, state / coast shorthands.
  { alias: 'lax', code: 'US' }, { alias: 'sjc', code: 'US' }, { alias: 'sfo', code: 'US' },
  { alias: 'sea', code: 'US' }, { alias: 'nyc', code: 'US' }, { alias: 'jfk', code: 'US' },
  { alias: 'ewr', code: 'US' }, { alias: 'iad', code: 'US' }, { alias: 'dfw', code: 'US' },
  { alias: 'ord', code: 'US' }, { alias: 'mia', code: 'US' }, { alias: 'atl', code: 'US' },
  { alias: 'phx', code: 'US' }, { alias: 'den', code: 'US' }, { alias: 'las', code: 'US' },
  { alias: 'pdx', code: 'US' }, { alias: 'bos', code: 'US' }, { alias: 'iah', code: 'US' },
  { alias: 'buf', code: 'US' }, { alias: 'slc', code: 'US' }, { alias: 'cmh', code: 'US' },
  { alias: 'newark', code: 'US' }, { alias: 'oregon', code: 'US' }, { alias: 'texas', code: 'US' },
  { alias: 'california', code: 'US' }, { alias: 'salt lake', code: 'US' },
  { alias: 'utah', code: 'US' }, { alias: 'ohio', code: 'US' },
  { alias: '圣何塞', code: 'US' }, { alias: '聖何塞', code: 'US' },
  { alias: '旧金山', code: 'US' }, { alias: '舊金山', code: 'US' },
  { alias: '西雅图', code: 'US' }, { alias: '西雅圖', code: 'US' },
  { alias: '纽约', code: 'US' }, { alias: '紐約', code: 'US' },
  { alias: '阿什本', code: 'US' }, { alias: '弗吉尼亚', code: 'US' }, { alias: '弗吉尼亞', code: 'US' },
  { alias: '达拉斯', code: 'US' }, { alias: '達拉斯', code: 'US' },
  { alias: '迈阿密', code: 'US' }, { alias: '邁阿密', code: 'US' },
  { alias: '亚特兰大', code: 'US' }, { alias: '亞特蘭大', code: 'US' },
  { alias: '凤凰城', code: 'US' }, { alias: '鳳凰城', code: 'US' },
  { alias: '拉斯维加斯', code: 'US' }, { alias: '拉斯維加斯', code: 'US' },
  { alias: '硅谷', code: 'US' }, { alias: '矽谷', code: 'US' },
  { alias: '圣克拉拉', code: 'US' }, { alias: '聖克拉拉', code: 'US' },
  { alias: '弗里蒙特', code: 'US' }, { alias: '俄勒冈', code: 'US' }, { alias: '俄勒岡', code: 'US' },
  { alias: '波士顿', code: 'US' }, { alias: '波士頓', code: 'US' },
  { alias: '德州', code: 'US' }, { alias: '加州', code: 'US' },
  { alias: '盐湖城', code: 'US' }, { alias: '鹽湖城', code: 'US' },
  { alias: '俄亥俄', code: 'US' },
  { alias: '美西', code: 'US' }, { alias: '美东', code: 'US' }, { alias: '美東', code: 'US' },
  { alias: '美中', code: 'US' },
  // GB — IATA + cities.
  { alias: 'lhr', code: 'GB' }, { alias: 'lon', code: 'GB' }, { alias: 'coventry', code: 'GB' },
  // DE — IATA + cities.
  { alias: 'dusseldorf', code: 'DE' }, { alias: '杜塞尔多夫', code: 'DE' }, { alias: '杜塞爾多夫', code: 'DE' },
  // CA — IATA + cities.
  { alias: 'yyz', code: 'CA' }, { alias: 'yvr', code: 'CA' }, { alias: 'yul', code: 'CA' },
  { alias: 'ottawa', code: 'CA' }, { alias: 'calgary', code: 'CA' }, { alias: 'edmonton', code: 'CA' },
  { alias: '渥太华', code: 'CA' }, { alias: '渥太華', code: 'CA' },
  { alias: '卡尔加里', code: 'CA' }, { alias: '卡爾加里', code: 'CA' },
  { alias: '埃德蒙顿', code: 'CA' }, { alias: '埃德蒙頓', code: 'CA' },
  // AU — IATA + cities.
  { alias: 'syd', code: 'AU' }, { alias: 'mel', code: 'AU' }, { alias: 'bne', code: 'AU' },
  { alias: 'per', code: 'AU' }, { alias: 'adelaide', code: 'AU' }, { alias: 'canberra', code: 'AU' },
  { alias: 'brisbane', code: 'AU' }, { alias: '布里斯班', code: 'AU' },
  { alias: '阿德莱德', code: 'AU' }, { alias: '阿德萊德', code: 'AU' },
  { alias: '堪培拉', code: 'AU' },
  // FR — IATA + cities.
  { alias: 'cdg', code: 'FR' }, { alias: 'lyon', code: 'FR' }, { alias: 'toulouse', code: 'FR' },
  { alias: 'nice', code: 'FR' }, { alias: '里昂', code: 'FR' }, { alias: '图卢兹', code: 'FR' },
  { alias: '圖盧茲', code: 'FR' }, { alias: '尼斯', code: 'FR' },
  // NL — IATA + cities.
  { alias: 'ams', code: 'NL' }, { alias: 'rotterdam', code: 'NL' }, { alias: '鹿特丹', code: 'NL' },
  { alias: '海牙', code: 'NL' },
  // IN — IATA + cities.
  { alias: 'bom', code: 'IN' }, { alias: 'del', code: 'IN' }, { alias: 'blr', code: 'IN' },
  { alias: 'maa', code: 'IN' }, { alias: 'hyd', code: 'IN' },
  { alias: 'kolkata', code: 'IN' }, { alias: 'pune', code: 'IN' },
  { alias: '加尔各答', code: 'IN' }, { alias: '加爾各答', code: 'IN' },
  { alias: '浦那', code: 'IN' },
  // TR — IATA + cities.
  { alias: 'ist', code: 'TR' }, { alias: 'ankara', code: 'TR' }, { alias: 'izmir', code: 'TR' },
  { alias: '安卡拉', code: 'TR' }, { alias: '伊兹密尔', code: 'TR' }, { alias: '伊茲密爾', code: 'TR' },
  // RU — IATA + cities.
  { alias: 'led', code: 'RU' }, { alias: 'svx', code: 'RU' },
  { alias: 'novosibirsk', code: 'RU' }, { alias: 'vladivostok', code: 'RU' },
  { alias: '新西伯利亚', code: 'RU' }, { alias: '新西伯利亞', code: 'RU' },
  { alias: '海参崴', code: 'RU' }, { alias: '海參崴', code: 'RU' },
  // AE — IATA + cities.
  { alias: 'dxb', code: 'AE' }, { alias: 'auh', code: 'AE' },
  { alias: '阿布扎比', code: 'AE' }, { alias: '沙迦', code: 'AE' },
  // AR — IATA + cities.
  { alias: 'eze', code: 'AR' }, { alias: 'cordoba', code: 'AR' }, { alias: '科尔多瓦', code: 'AR' },
  { alias: '科爾多瓦', code: 'AR' },
  // AT — IATA + cities.
  { alias: 'vie', code: 'AT' }, { alias: 'vienna', code: 'AT' }, { alias: 'salzburg', code: 'AT' },
  { alias: '维也纳', code: 'AT' }, { alias: '維也納', code: 'AT' },
  { alias: '萨尔茨堡', code: 'AT' }, { alias: '薩爾茨堡', code: 'AT' },
  // AL — capital.
  { alias: 'tirana', code: 'AL' }, { alias: 'tia', code: 'AL' }, { alias: '地拉那', code: 'AL' },
  // MY — IATA + cities.
  { alias: 'kul', code: 'MY' }, { alias: 'penang', code: 'MY' }, { alias: 'johor', code: 'MY' },
  { alias: '槟城', code: 'MY' }, { alias: '檳城', code: 'MY' }, { alias: '新山', code: 'MY' },
  // TH — IATA + cities.
  { alias: 'bkk', code: 'TH' }, { alias: 'dmk', code: 'TH' }, { alias: 'phuket', code: 'TH' },
  { alias: 'chiang mai', code: 'TH' }, { alias: '普吉', code: 'TH' },
  { alias: '清迈', code: 'TH' }, { alias: '清邁', code: 'TH' },
  // VN — IATA + cities.
  { alias: 'sgn', code: 'VN' }, { alias: 'dad', code: 'VN' },
  { alias: '胡志明市', code: 'VN' }, { alias: '岘港', code: 'VN' }, { alias: '峴港', code: 'VN' },
  { alias: '芽庄', code: 'VN' }, { alias: '芽莊', code: 'VN' },
  // PH — IATA + cities.
  { alias: 'mnl', code: 'PH' }, { alias: 'ceb', code: 'PH' },
  { alias: '宿务', code: 'PH' }, { alias: '宿霧', code: 'PH' },
  { alias: '达沃', code: 'PH' }, { alias: '達沃', code: 'PH' },
  // ID — IATA + cities.
  { alias: 'cgk', code: 'ID' }, { alias: 'sub', code: 'ID' }, { alias: 'bali', code: 'ID' },
  { alias: 'denpasar', code: 'ID' }, { alias: '巴厘岛', code: 'ID' }, { alias: '峇里島', code: 'ID' },
  { alias: '登巴萨', code: 'ID' }, { alias: '登巴薩', code: 'ID' },
  // CH — IATA + cities.
  { alias: 'zrh', code: 'CH' }, { alias: 'gva', code: 'CH' }, { alias: 'basel', code: 'CH' },
  { alias: 'bern', code: 'CH' }, { alias: '巴塞尔', code: 'CH' }, { alias: '巴塞爾', code: 'CH' },
  { alias: '伯尔尼', code: 'CH' }, { alias: '伯爾尼', code: 'CH' },
  // SE — IATA + cities.
  { alias: 'arn', code: 'SE' }, { alias: 'gothenburg', code: 'SE' }, { alias: 'malmo', code: 'SE' },
  { alias: '哥德堡', code: 'SE' }, { alias: '马尔默', code: 'SE' }, { alias: '馬爾默', code: 'SE' },
  // IT — IATA + cities.
  { alias: 'mxp', code: 'IT' }, { alias: 'fco', code: 'IT' }, { alias: 'venice', code: 'IT' },
  { alias: 'florence', code: 'IT' }, { alias: 'naples', code: 'IT' }, { alias: 'turin', code: 'IT' },
  { alias: '威尼斯', code: 'IT' }, { alias: '佛罗伦萨', code: 'IT' }, { alias: '佛羅倫斯', code: 'IT' },
  { alias: '那不勒斯', code: 'IT' }, { alias: '都灵', code: 'IT' }, { alias: '杜林', code: 'IT' },
  // ES — IATA + cities.
  { alias: 'bcn', code: 'ES' }, { alias: 'valencia', code: 'ES' }, { alias: 'seville', code: 'ES' },
  { alias: '瓦伦西亚', code: 'ES' }, { alias: '瓦倫西亞', code: 'ES' },
  { alias: '塞维利亚', code: 'ES' }, { alias: '塞維利亞', code: 'ES' },
  // BR — IATA + cities.
  { alias: 'gru', code: 'BR' }, { alias: 'gig', code: 'BR' }, { alias: 'brasilia', code: 'BR' },
  { alias: '巴西利亚', code: 'BR' }, { alias: '巴西利亞', code: 'BR' },
  // MX — IATA + cities.
  { alias: 'mty', code: 'MX' }, { alias: 'cancun', code: 'MX' }, { alias: 'guadalajara', code: 'MX' },
  { alias: '坎昆', code: 'MX' }, { alias: '瓜达拉哈拉', code: 'MX' }, { alias: '瓜達拉哈拉', code: 'MX' }
];

/** ISO-2 code → Chinese display label. */
const REGION_LABELS: Map<string, string> = new Map<string, string>();
REGION_LABELS.set('US', '美国');
REGION_LABELS.set('JP', '日本');
REGION_LABELS.set('SG', '新加坡');
REGION_LABELS.set('TW', '台湾');
REGION_LABELS.set('HK', '香港');
REGION_LABELS.set('MO', '澳门');
REGION_LABELS.set('CN', '中国');
REGION_LABELS.set('KR', '韩国');
REGION_LABELS.set('GB', '英国');
REGION_LABELS.set('DE', '德国');
REGION_LABELS.set('FR', '法国');
REGION_LABELS.set('NL', '荷兰');
REGION_LABELS.set('CA', '加拿大');
REGION_LABELS.set('AU', '澳大利亚');
REGION_LABELS.set('IN', '印度');
REGION_LABELS.set('ID', '印度尼西亚');
REGION_LABELS.set('RO', '罗马尼亚');
REGION_LABELS.set('OM', '阿曼');
REGION_LABELS.set('RU', '俄罗斯');
REGION_LABELS.set('BY', '白俄罗斯');
REGION_LABELS.set('IR', '伊朗');
REGION_LABELS.set('KP', '朝鲜');
REGION_LABELS.set('CU', '古巴');
REGION_LABELS.set('SY', '叙利亚');
REGION_LABELS.set('VE', '委内瑞拉');
REGION_LABELS.set('MM', '缅甸');
REGION_LABELS.set('SD', '苏丹');
REGION_LABELS.set('CH', '瑞士');
REGION_LABELS.set('SE', '瑞典');
REGION_LABELS.set('NO', '挪威');
REGION_LABELS.set('FI', '芬兰');
REGION_LABELS.set('IT', '意大利');
REGION_LABELS.set('ES', '西班牙');
REGION_LABELS.set('BR', '巴西');
REGION_LABELS.set('MX', '墨西哥');
REGION_LABELS.set('AR', '阿根廷');
REGION_LABELS.set('VN', '越南');
REGION_LABELS.set('TH', '泰国');
REGION_LABELS.set('MY', '马来西亚');
REGION_LABELS.set('PH', '菲律宾');
REGION_LABELS.set('TR', '土耳其');
REGION_LABELS.set('AE', '阿联酋');
REGION_LABELS.set('IL', '以色列');
REGION_LABELS.set('ZA', '南非');
REGION_LABELS.set('NZ', '新西兰');
REGION_LABELS.set('IE', '爱尔兰');
REGION_LABELS.set('PL', '波兰');
REGION_LABELS.set('UA', '乌克兰');
REGION_LABELS.set('KH', '柬埔寨');
REGION_LABELS.set('LA', '老挝');
REGION_LABELS.set('NP', '尼泊尔');
REGION_LABELS.set('PK', '巴基斯坦');
REGION_LABELS.set('BD', '孟加拉');
REGION_LABELS.set('LK', '斯里兰卡');
REGION_LABELS.set('KZ', '哈萨克斯坦');
REGION_LABELS.set('MN', '蒙古');
REGION_LABELS.set('AT', '奥地利');
REGION_LABELS.set('BE', '比利时');
REGION_LABELS.set('DK', '丹麦');
REGION_LABELS.set('CZ', '捷克');
REGION_LABELS.set('HU', '匈牙利');
REGION_LABELS.set('PT', '葡萄牙');
REGION_LABELS.set('GR', '希腊');
REGION_LABELS.set('LU', '卢森堡');
REGION_LABELS.set('BG', '保加利亚');
REGION_LABELS.set('EE', '爱沙尼亚');
REGION_LABELS.set('LV', '拉脱维亚');
REGION_LABELS.set('LT', '立陶宛');
REGION_LABELS.set('CL', '智利');
REGION_LABELS.set('CO', '哥伦比亚');
REGION_LABELS.set('PE', '秘鲁');
REGION_LABELS.set('EG', '埃及');
REGION_LABELS.set('NG', '尼日利亚');
REGION_LABELS.set('KE', '肯尼亚');
REGION_LABELS.set('MA', '摩洛哥');
REGION_LABELS.set('DZ', '阿尔及利亚');
REGION_LABELS.set('QA', '卡塔尔');
REGION_LABELS.set('KW', '科威特');
REGION_LABELS.set('BH', '巴林');
REGION_LABELS.set('JO', '约旦');
REGION_LABELS.set('LB', '黎巴嫩');
REGION_LABELS.set('IQ', '伊拉克');
REGION_LABELS.set('SA', '沙特');
REGION_LABELS.set('AL', '阿尔巴尼亚');

/** Full alias tables (base + extended), used by classification and search. */
const ALL_COUNTRY_ALIASES: Array<RegionAliasEntry> =
  COUNTRY_ALIASES.concat(COUNTRY_EXTRA_ALIASES);
const ALL_CITY_ALIASES: Array<RegionAliasEntry> =
  CITY_ALIASES.concat(CITY_EXTRA_ALIASES);

/** Longest-first sorted alias tables (module init, deterministic). */
const COUNTRY_ALIASES_SORTED: Array<RegionAliasEntry> = ALL_COUNTRY_ALIASES.slice()
  .sort((a: RegionAliasEntry, b: RegionAliasEntry): number => b.alias.length - a.alias.length);
const CITY_ALIASES_SORTED: Array<RegionAliasEntry> = ALL_CITY_ALIASES.slice()
  .sort((a: RegionAliasEntry, b: RegionAliasEntry): number => b.alias.length - a.alias.length);

/** Known ISO-2 codes accepted by the uppercase-token pass. */
const REGION_CODE_SET: Set<string> = new Set<string>();
function collectCodes(entries: Array<RegionAliasEntry>): void {
  for (const e of entries) {
    REGION_CODE_SET.add(e.code);
  }
}
collectCodes(ALL_COUNTRY_ALIASES);
collectCodes(ALL_CITY_ALIASES);

/**
 * Search vocabulary for one region code: every CN / Traditional CN / EN /
 * IATA / city alias plus the display label, space-joined. The node explorer
 * appends this to its search haystack, so `LAX`, `洛杉矶`, `东京`, `NRT`,
 * `狮城`, `SIN`, `HKG` or `美国` each match every node in that region.
 */
const REGION_SEARCH_ALIAS_CACHE: Map<string, string> = new Map<string, string>();
export function regionSearchAliases(code: string): string {
  const upper: string = code.trim().toUpperCase();
  if (upper.length === 0 || upper === REGION_OTHER || !REGION_CODE_SET.has(upper)) {
    return '';
  }
  const cached: string | undefined = REGION_SEARCH_ALIAS_CACHE.get(upper);
  if (cached !== undefined) {
    return cached;
  }
  const parts: Array<string> = [regionLabelOf(upper)];
  for (let i = 0; i < ALL_COUNTRY_ALIASES.length; i++) {
    const entry: RegionAliasEntry = ALL_COUNTRY_ALIASES[i];
    if (entry.code === upper) {
      parts.push(entry.alias);
    }
  }
  for (let i = 0; i < ALL_CITY_ALIASES.length; i++) {
    const entry: RegionAliasEntry = ALL_CITY_ALIASES[i];
    if (entry.code === upper) {
      parts.push(entry.alias);
    }
  }
  const joined: string = parts.join(' ');
  REGION_SEARCH_ALIAS_CACHE.set(upper, joined);
  return joined;
}

/**
 * Bounded UPPERCASE US state / metro tokens (`LA`, `SF`, `NY`, `VA`, `CA`,
 * `DC`). `CA` (Canada) and `LA` (Laos) are real ISO codes, so those two are
 * only re-attributed to the US when the same name also carries an
 * unambiguous US city/state word (`Los Angeles CA 01`).
 */
const US_UPPER_TOKENS: Set<string> = new Set<string>(['LA', 'SF', 'NY', 'VA', 'CA', 'DC']);
const US_ISO_CONFLICT_CODES: Set<string> = new Set<string>(['CA', 'LA']);

function hasStandaloneUpperToken(raw: string, token: string): boolean {
  let from = 0;
  while (from <= raw.length - token.length) {
    const idx = raw.indexOf(token, from);
    if (idx < 0) {
      return false;
    }
    const beforeOk = idx === 0 || !isUpperAscii(raw.charAt(idx - 1));
    const end = idx + token.length;
    const afterOk = end >= raw.length || !isUpperAscii(raw.charAt(end));
    if (beforeOk && afterOk) {
      return true;
    }
    from = idx + 1;
  }
  return false;
}

/** True when the (lowercased) text carries an unambiguous US city/state word. */
function hasUsContext(text: string): boolean {
  const anchors: Array<string> = ['los angeles', 'san francisco', 'san jose', 'new york',
    'virginia', 'california', 'washington', 'seattle', 'chicago', 'dallas', 'miami',
    'atlanta', 'boston', 'houston', 'phoenix', 'denver', 'ashburn', 'silicon valley',
    'santa clara', 'fremont', '洛杉矶', '洛城', '旧金山', '圣何塞', '纽约', '阿什本',
    '弗吉尼亚', '加州', '美西', '美东', '美中'];
  for (let i = 0; i < anchors.length; i++) {
    if (findBoundaryMatch(text, anchors[i]) >= 0) {
      return true;
    }
  }
  return false;
}

/** Chinese display label for a region code (falls back to the code itself). */
export function regionLabelOf(code: string): string {
  const label = REGION_LABELS.get(code);
  return label !== undefined ? label : code;
}

interface RegionSpan {
  start: number;
  end: number;
}

interface TextClassResult {
  code: string;
  label: string;
  reason: string;
}

function isLowerAscii(ch: string): boolean {
  return ch >= 'a' && ch <= 'z';
}

function isUpperAscii(ch: string): boolean {
  return ch >= 'A' && ch <= 'Z';
}

function isAsciiAlias(alias: string): boolean {
  for (let i = 0; i < alias.length; i++) {
    if (alias.charCodeAt(i) >= 128) {
      return false;
    }
  }
  return true;
}

/**
 * Word-boundary aware lookup (port of the Lua `contains()`).
 *
 * ASCII aliases only count when the characters immediately before/after the
 * occurrence are not `[a-z]` (so `us` never matches `russia`). CJK / flag
 * aliases carry no ASCII word boundary at all: real airport names glue an
 * ASCII prefix straight onto the region (`V新加坡 01`, `AWS-JP10`,
 * `IEPL香港02`), and applying the lowercase-letter rule to them silently
 * missed every such node. Scans all occurrences and returns the first valid
 * one, or -1.
 */
function findBoundaryMatch(text: string, alias: string): number {
  if (alias.length === 0) {
    return -1;
  }
  const boundaryAware: boolean = isAsciiAlias(alias);
  let from = 0;
  while (from <= text.length - alias.length) {
    const idx = text.indexOf(alias, from);
    if (idx < 0) {
      return -1;
    }
    if (!boundaryAware) {
      return idx;
    }
    const beforeOk = idx === 0 || !isLowerAscii(text.charAt(idx - 1));
    const end = idx + alias.length;
    const afterOk = end >= text.length || !isLowerAscii(text.charAt(end));
    if (beforeOk && afterOk) {
      return idx;
    }
    from = idx + 1;
  }
  return -1;
}

function isCoveredBySpan(spans: Array<RegionSpan>, start: number, end: number): boolean {
  for (const s of spans) {
    if (start >= s.start && end <= s.end) {
      return true;
    }
  }
  return false;
}

/**
 * Two-letter ISO aliases that are ALSO ordinary English words. Matching them
 * in the lowercased pass misclassifies names like `No.1 Premium` as Norway
 * and `IT 01` style words as Italy. They are accepted only as UPPERCASE ISO
 * tokens by Pass 2 (`NO`, `IT`, `MY`, `AT`, `BE`, `IN`).
 */
const LOWERCASE_AMBIGUOUS_ALIASES: Set<string> = new Set<string>(
  ['no', 'it', 'my', 'at', 'be', 'in']);

/** Pass 1 (longest-first countries + span suppression) and Pass 2 (ISO-2 tokens). */
function passCountries(text: string, raw: string, found: Set<string>, spans: Array<RegionSpan>): void {
  for (const entry of COUNTRY_ALIASES_SORTED) {
    if (entry.alias.length === 2 && isAsciiAlias(entry.alias) &&
      LOWERCASE_AMBIGUOUS_ALIASES.has(entry.alias)) {
      // Uppercase ISO tokens are handled by Pass 2 on the raw string.
      continue;
    }
    const idx = findBoundaryMatch(text, entry.alias);
    if (idx < 0) {
      continue;
    }
    const end = idx + entry.alias.length;
    if (isCoveredBySpan(spans, idx, end)) {
      continue;
    }
    found.add(entry.code);
    spans.push({ start: idx, end: end });
  }
  // Pass 2: standalone uppercase ISO-2 tokens in the RAW string.
  // `%f[%u](%u%u)%f[^%u]` semantics: two uppercase letters not preceded or
  // followed by another uppercase letter.
  for (let i = 0; i + 1 < raw.length; i++) {
    if (!isUpperAscii(raw.charAt(i)) || !isUpperAscii(raw.charAt(i + 1))) {
      continue;
    }
    if (i > 0 && isUpperAscii(raw.charAt(i - 1))) {
      continue;
    }
    if (i + 2 < raw.length && isUpperAscii(raw.charAt(i + 2))) {
      continue;
    }
    const code = raw.charAt(i) + raw.charAt(i + 1);
    if (REGION_CODE_SET.has(code)) {
      found.add(code);
    }
  }
  // Pass 2b: bounded UPPERCASE US state / metro tokens (`LAX`-style names
  // often carry `LA` / `SF` / `NY` / `VA` / `CA` / `DC` as a standalone
  // token). CA/LA collide with the ISO codes for Canada/Laos, so they only
  // count when an unambiguous US city word is present too.
  const usContext: boolean = hasUsContext(text);
  US_UPPER_TOKENS.forEach((token: string): void => {
    if (!hasStandaloneUpperToken(raw, token)) {
      return;
    }
    if (US_ISO_CONFLICT_CODES.has(token) && !usContext) {
      return;
    }
    found.add('US');
  });
}

/** True when every found code is US or a US-conflicting ISO token. */
function onlyUsAndConflictCodes(found: Set<string>): boolean {
  let hasUs: boolean = false;
  let onlyUs: boolean = true;
  found.forEach((code: string): void => {
    if (code === 'US') {
      hasUs = true;
    } else if (!US_ISO_CONFLICT_CODES.has(code)) {
      onlyUs = false;
    }
  });
  return hasUs && onlyUs;
}

/** Pass 3: city aliases, only when the country pass was inconclusive. */
function passCities(text: string, found: Set<string>): void {
  for (const entry of CITY_ALIASES_SORTED) {
    if (findBoundaryMatch(text, entry.alias) >= 0) {
      found.add(entry.code);
    }
  }
}

function singleCodeOf(found: Set<string>): string {
  let only = '';
  found.forEach((code: string): void => {
    only = code;
  });
  return only;
}

function classifyText(raw: string): TextClassResult {
  const text = raw.toLowerCase();
  const found = new Set<string>();
  const spans: Array<RegionSpan> = [];
  passCountries(text, raw, found, spans);
  if (found.size === 1) {
    const code = singleCodeOf(found);
    // `CA` / `LA` alone mean Canada / Laos; with a US city word in the same
    // name (`Los Angeles CA 01`) the token is the US state / metro instead.
    if (US_ISO_CONFLICT_CODES.has(code) && hasUsContext(text)) {
      return { code: 'US', label: regionLabelOf('US'), reason: REASON_CITY };
    }
    return { code: code, label: regionLabelOf(code), reason: REASON_COUNTRY };
  }
  if (found.size > 1) {
    if (onlyUsAndConflictCodes(found) && hasUsContext(text)) {
      return { code: 'US', label: regionLabelOf('US'), reason: REASON_CITY };
    }
    return { code: REGION_OTHER, label: AMBIGUOUS_LABEL, reason: REASON_AMBIGUOUS };
  }
  passCities(text, found);
  if (found.size === 1) {
    const code = singleCodeOf(found);
    return { code: code, label: regionLabelOf(code), reason: REASON_CITY };
  }
  if (found.size > 1) {
    return { code: REGION_OTHER, label: AMBIGUOUS_LABEL, reason: REASON_AMBIGUOUS };
  }
  return { code: REGION_OTHER, label: OTHER_LABEL, reason: REASON_UNRECOGNIZED };
}

function tierForCode(code: string, blocked: Array<string>, preferred: Array<string>): RegionTier {
  if (code === REGION_OTHER) {
    return RegionTier.UNKNOWN;
  }
  if (blocked.indexOf(code) >= 0) {
    return RegionTier.BLOCKED;
  }
  if (code === 'US') {
    return RegionTier.UNITED_STATES;
  }
  if (code === 'JP') {
    return RegionTier.JAPAN;
  }
  if (code === 'SG') {
    return RegionTier.SINGAPORE;
  }
  if (preferred.indexOf(code) >= 0) {
    return RegionTier.SUPPORTED;
  }
  return RegionTier.SUPPORTED;
}

/**
 * Classify a node name into a region verdict.
 *
 * @param rawName the airport-authored node label (checked first)
 * @param serverFallback optional server hostname, consulted only when the
 *        raw name is fully unrecognized (port of the address fallback)
 * @param blockedRegions regions mapped to RegionTier.BLOCKED
 * @param preferredRegions regions the US-ChatGPT persona prefers
 */
export function classifyNodeRegion(rawName: string, serverFallback?: string,
  blockedRegions?: Array<string>, preferredRegions?: Array<string>): RegionMatch {
  const blocked = blockedRegions !== undefined ? blockedRegions : DEFAULT_BLOCKED_REGIONS;
  const preferred = preferredRegions !== undefined ? preferredRegions : DEFAULT_PREFERRED_REGIONS;
  const result = classifyText(rawName !== undefined ? rawName : '');
  if (result.reason === REASON_UNRECOGNIZED && serverFallback !== undefined && serverFallback.length > 0) {
    const fb = classifyText(serverFallback);
    if (fb.reason === REASON_COUNTRY || fb.reason === REASON_CITY) {
      return {
        code: fb.code,
        label: fb.label,
        tier: tierForCode(fb.code, blocked, preferred),
        reason: REASON_SERVER
      };
    }
  }
  return {
    code: result.code,
    label: result.label,
    tier: tierForCode(result.code, blocked, preferred),
    reason: result.reason
  };
}
