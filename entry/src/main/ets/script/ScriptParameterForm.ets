import { JsonVal, JT_OBJ, JT_STR, JT_BOOL, JT_ARR } from '../hdc/Json';
import { parseScriptJson, scriptJson } from './ScriptInputs';

class ParameterField {
  key: string = '';
  label: string = '';
  type: string = 'string';
  format: string = '';
  text: string = '';
  required: boolean = false;
  choices: string[] = [];
}

/** Forms for scalar inputs; nested objects/arrays remain explicit JSON editors. */
@Component
export struct ScriptParameterForm {
  @Prop @Watch('load') schema: string = '';
  @Link value: string;
  @State private fields: ParameterField[] = [];
  @State private problem: string = '';

  aboutToAppear(): void { this.load(); }
  private load(): void {
    try {
      const root: JsonVal = parseScriptJson(this.schema);
      const properties: JsonVal | null = root.get('properties');
      const required: JsonVal | null = root.get('required');
      const values: JsonVal = parseScriptJson(this.value);
      const fields: ParameterField[] = [];
      properties?.obj.forEach((property: JsonVal, key: string) => {
        const field: ParameterField = new ParameterField(); field.key = key;
        field.required = required !== null && required.arr.some((item: JsonVal): boolean => item.str === key);
        field.label = (property.getStr('title') || key) + (field.required ? ' *' : '');
        field.type = property.getStr('type'); field.format = property.getStr('format');
        const choices: JsonVal | null = property.get('enum');
        if (choices !== null) { field.choices = choices.arr.map((item: JsonVal): string => item.type === JT_STR ? item.str : scriptJson(item)); }
        const input: JsonVal | null = values.get(key) || property.get('default');
        if (input !== null) { field.text = input.type === JT_STR ? input.str : scriptJson(input); values.obj.set(key, input); }
        fields.push(field);
      });
      this.fields = fields; this.value = scriptJson(values); this.problem = '';
    } catch (error) { this.problem = (error as Error).message; }
  }
  private update(field: ParameterField, text: string): void {
    try {
      const values: JsonVal = parseScriptJson(this.value); let input: JsonVal;
      if (field.type === 'string') { input = new JsonVal(); input.type = JT_STR; input.str = text; }
      else if (text.length === 0) { values.obj.delete(field.key); this.value = scriptJson(values); return; }
      else {
        try { input = parseScriptJson(text); }
        catch (_) { input = new JsonVal(); input.type = JT_STR; input.str = text; }
      }
      values.obj.set(field.key, input); this.value = scriptJson(values); this.problem = '';
    } catch (error) { this.problem = (error as Error).message; }
  }
  build() {
    Column({ space: 8 }) {
      if (this.problem.length > 0) { Text(this.problem).fontColor($r('app.color.v2_error')).fontSize(12) }
      if (this.fields.length === 0) { Text('无需填写参数').fontSize(13).fontColor($r('app.color.v2_muted')) }
      ForEach(this.fields, (field: ParameterField) => {
        Column({ space: 5 }) {
          Text(field.label).fontSize(13).fontColor($r('app.color.v2_text')).width('100%')
          if (field.choices.length > 0) {
            Select(field.choices.map((value: string): SelectOption => { return { value: value }; }))
              .value(field.text || '请选择').width('100%').height(44)
              .fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_card'))
              .onSelect((_index: number, value: string) => { this.update(field, value); })
          } else if (field.type === 'boolean') {
            Select([{ value: '未设置' }, { value: 'true' }, { value: 'false' }])
              .selected(field.text === 'true' ? 1 : field.text === 'false' ? 2 : 0).height(44)
              .fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_card'))
              .value(field.text || '未设置').onSelect((index: number) => { this.update(field, index === 1 ? 'true' : index === 2 ? 'false' : ''); })
          } else if (field.type === 'object' || field.type === 'array') {
            TextArea({ text: field.text, placeholder: field.type === 'array' ? 'JSON 数组，如 []' : 'JSON 对象，如 {}' })
              .height(90).fontSize(12).fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_card'))
              .onChange((value: string) => { this.update(field, value); })
          } else {
            TextInput({ text: field.text, placeholder: field.format === 'decimal' ? '金额文本，如 406.31' : field.format === 'secret-reference' ? 'secret://引用名称' : field.type })
              .height(44).fontSize(13).fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_card'))
              .onChange((value: string) => { this.update(field, value); })
          }
        }.width('100%')
      }, (field: ParameterField): string => field.key)
    }.width('100%')
  }
}
